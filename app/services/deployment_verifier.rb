require "net/http"
require "securerandom"

# Proves a succeeded deployment is what it claims to be, and records the proof.
#
# "Succeeded" has always meant the deploy tool exited zero. What an operator then
# did by hand after every deploy was three checks, and they are the checks here:
#
#   running_sha      — the box is running the commit this deployment shipped
#                      (ReleaseDriftDetector reads it off the running image tag)
#   health           — the health URL answers 200 on a cache-busted path, so a
#                      CDN or proxy cannot answer for a release that is not up
#   registry_private — the image repository is not readable anonymously, because
#                      an image carries the app's source
#
# Each check is pass / fail / unknown / skip. UNKNOWN IS NEVER A PASS: a box that
# could not be inspected says nothing about what it runs. Skip means the check
# does not apply to this shape (a docker app pushes no image anywhere).
#
# The runbook's verify step is then set to the outcome — ticked when everything
# that applies passed, unticked otherwise, so a step an earlier deploy ticked does
# not keep vouching for a release it never saw.
class DeploymentVerifier
  CHECKS = %w[running_sha health registry_private].freeze
  # The release was just swapped in; give a booting app a moment, not a minute.
  HEALTH_ATTEMPTS = 3
  HEALTH_BACKOFF = 5
  # Checklist ids that mean "verify the release" across the shape recipes.
  VERIFY_ITEM_IDS = %w[verify verify-origin verify-release].freeze

  # Net::HTTP behind one method, so a test can answer without a network.
  #
  # Given an `address`, the socket goes there and nowhere else: `ipaddr` keeps the
  # hostname for TLS and the Host header without resolving it a second time, and
  # no proxy is consulted, because a proxy would do that second lookup for us.
  # Redirects are never followed — a 302 is an answer, and not a 200. A pinned
  # request does not read the body either: only the status is asked for, and the
  # far end is not one anybody vetted, so it does not choose how much we read.
  class Http
    def get(uri, address: nil)
      request = Net::HTTP::Get.new(uri)
      request["Cache-Control"] = "no-cache"
      request["Pragma"] = "no-cache"
      request["User-Agent"] = "Conductor deploy verification"
      client(uri, address).start do |h|
        return h.request(request).code.to_i unless address

        h.request(request) { |response| return response.code.to_i }
      end
    end

    private

    def client(uri, address)
      http = address ? Net::HTTP.new(uri.hostname, uri.port, nil) : Net::HTTP.new(uri.hostname, uri.port)
      http.ipaddr = address if address
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = 5
      http.read_timeout = 10
      http
    end
  end

  def initialize(deployment, drift: nil, http: Http.new, visibility: nil, sleeper: ->(s) { sleep(s) })
    @deployment = deployment
    @app = deployment.app
    @drift = drift
    @http = http
    @visibility = visibility
    @sleeper = sleeper
  end

  def verify!
    checks = [ guarded("running_sha") { running_sha_check },
               guarded("health") { health_check },
               guarded("registry_private") { registry_check } ]
    passed = checks.none? { |c| %w[fail unknown].include?(c["status"]) }
    record = { "passed" => passed, "checked_at" => Time.current.iso8601, "checks" => checks }
    record.merge!(tick_checklist(passed))
    @deployment.update!(verification: record)
    record
  end

  private

  def running_sha_check
    # A published image has no commit: the release is the image's own id.
    target = (@app.source_image.present? ? @deployment.release_version : @deployment.commit_sha).to_s
    return check("running_sha", "unknown", "this deployment recorded no commit to compare against") if target.blank?
    return check("running_sha", "skip", "native app — no container image carries the release") if @app.native?

    result = (@drift || ReleaseDriftDetector.new(@app)).result
    running = result.running_sha.to_s
    if running.blank? || result.status == "unknown"
      return check("running_sha", "unknown", "could not read the running release: #{result.detail}")
    end

    if same_commit?(running, target)
      check("running_sha", "pass", "running #{running.first(12)} — the commit this deployment shipped")
    else
      check("running_sha", "fail", "running #{running.first(12)}, but this deployment shipped #{target.first(12)}")
    end
  end

  def health_check
    return check("health", "unknown", "the app has no domain to check") if @app.domain.blank?

    uri = health_uri
    code = nil
    HEALTH_ATTEMPTS.times do |attempt|
      @sleeper.call(HEALTH_BACKOFF * attempt) if attempt.positive?
      code = begin
        @http.get(uri, address: address_to_dial(uri))
      rescue EgressGuard::Refused => e
        return check("health", "unknown", "#{display(uri)} was not checked: #{e.message}")
      rescue StandardError => e
        "#{e.class}: #{e.message}"
      end
      return check("health", "pass", "#{display(uri)} answered 200") if code == 200
    end
    check("health", "fail", "#{display(uri)} answered #{code} after #{HEALTH_ATTEMPTS} attempts")
  end

  # This check runs FROM the control plane, so for an org the operator did not vet
  # it is an egress like any SSH connection or uptime probe (plan 02 § 5.4): the
  # domain is resolved through EgressGuard on EVERY attempt, and that answer is
  # what gets dialled. nil for a vetted org — its apps may live on a private
  # network or on loopback behind a host proxy, and are checked as before.
  def address_to_dial(uri)
    org = @app.organization
    return nil unless org&.untrusted_network_origin?

    EgressGuard.resolve!(uri.hostname, organization: org)
  end

  def registry_check
    unless @app.kamal?
      return check("registry_private", "skip", "#{@app.deploy_method} app — Conductor pushes no image to a registry")
    end
    # The registry host is the org's to choose, so for one Conductor runs no Kamal
    # for, asking would be an unguarded request to an address nobody vetted.
    if @app.control_plane_refusal
      return check("registry_private", "unknown", "not asked — #{@app.control_plane_refusal}")
    end
    if DeployPreflight::PUBLIC_ACK.then { |key| @app.env_hash[key].to_s.strip.downcase.in?(%w[true 1 yes]) }
      return check("registry_private", "skip", "#{DeployPreflight::PUBLIC_ACK} declares this image public on purpose")
    end

    result = (@visibility || RegistryVisibility.new(@app)).check
    case result.status
    when :not_public then check("registry_private", "pass", "#{result.repository} on #{result.registry}: #{result.detail}")
    when :public     then check("registry_private", "fail", "#{result.repository} on #{result.registry} is PUBLIC — #{result.detail}")
    else                  check("registry_private", "unknown", result.detail.to_s)
    end
  end

  # One collaborator failing must not take the others down, and must not read as
  # a pass — it is the definition of unknown.
  def guarded(key)
    yield
  rescue StandardError => e
    check(key, "unknown", "check failed to run: #{e.class}: #{e.message}")
  end

  # The verify step belongs to the CURRENT release. The check and the write happen
  # under a lock on the app row, so a newer deploy that succeeded while this one
  # was still retrying its health check cannot have its step overwritten by an
  # older verification (succeed! takes the same row when it updates the app).
  def tick_checklist(passed)
    App.transaction do
      @app.lock!
      return { "checklist_ticked" => false, "checklist_note" => "superseded by a newer deployment" } unless current_release?

      write_checklist(passed)
    end
  end

  def current_release?
    @app.deployments.successful.order(:created_at, :id).last&.id == @deployment.id
  end

  def write_checklist(passed)
    runbook = AppRunbook.new(@app, actor_ref: "system:deploy-verification")
    item = runbook.resolve.checklist.find { |i| VERIFY_ITEM_IDS.include?(i[:id].to_s) }
    return { "checklist_ticked" => false, "checklist_note" => "this app's runbook has no verify step" } unless item
    return { "checklist_ticked" => passed, "checklist_item" => item[:id] } if item[:done] == passed

    runbook.check_item(item_id: item[:id], done: passed)
    { "checklist_ticked" => passed, "checklist_item" => item[:id] }
  rescue StandardError => e
    { "checklist_ticked" => false, "checklist_note" => "could not update the verify step: #{e.message}" }
  end

  # A random token per check, so no cache between here and the app can have seen it.
  def health_uri
    path = @app.health_check_path.presence || "/up"
    URI("https://#{@app.domain}#{path}?conductor_verify=#{SecureRandom.hex(8)}")
  end

  def display(uri) = "#{uri.scheme}://#{uri.host}#{uri.path}"

  def same_commit?(a, b)
    short, long = [ a, b ].sort_by(&:length)
    short.length >= 7 && long.start_with?(short)
  end

  def check(key, status, detail) = { "key" => key, "status" => status, "detail" => detail }
end
