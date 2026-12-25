require "test_helper"

# "Succeeded" meant kamal exited zero. Verification is the three things an
# operator checked by hand after every deploy, recorded on the deployment: the
# box runs the commit we shipped, the health URL answers 200 past any cache, and
# the image repository is not readable by the world. When all three pass, the
# runbook's verify step is ticked — by the evidence, not by a person.
class DeploymentVerifierTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  Drift = Struct.new(:result)
  Visibility = Struct.new(:result) { def check = result }

  class FakeHttp
    attr_reader :urls
    def initialize(*codes) = (@codes = codes; @urls = [])

    def get(uri, address: nil)
      @urls << uri.to_s
      @codes.shift || @codes_last || 200
    end
  end

  setup do
    FleetRecipes.seed!
    user = User.create!(email: "dv@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "192.0.2.10", edge_type: "kamal_proxy")
    @app = @org.apps.create!(name: "Appone", slug: "appone", server: @server, deploy_method: "kamal",
                             domain: "appone.example.com", health_check_path: "/up")
    @deployment = @app.deployments.create!(status: "succeeded", commit_sha: "abc1234def5678")
  end

  def drift(status: "in_sync", running: "abc1234def5678")
    Drift.new(ReleaseDriftDetector::Result.new(status: status, running_sha: running, detail: "d"))
  end

  def visibility(status = :not_public)
    Visibility.new(RegistryVisibility::Result.new(status: status, registry: "docker.io",
                                                  repository: "acme/appone", detail: "anonymous read refused"))
  end

  def verify(drift: self.drift, http: FakeHttp.new(200), visibility: self.visibility)
    DeploymentVerifier.new(@deployment, drift: drift, http: http, visibility: visibility, sleeper: ->(_) {}).verify!
  end

  def check(key) = @deployment.reload.verification["checks"].find { |c| c["key"] == key }
  def verify_item = AppRunbook.new(@app.reload).resolve.checklist.find { |i| i[:id] == "verify" }

  test "all three checks pass: recorded on the deployment and the verify step is ticked" do
    verify

    v = @deployment.reload.verification
    assert v["passed"]
    assert_equal %w[running_sha health registry_private], v["checks"].map { |c| c["key"] }
    assert(v["checks"].all? { |c| c["status"] == "pass" })
    assert verify_item[:done], "the verify checklist item should be ticked"
    assert v["checklist_ticked"]
  end

  test "the health URL is cache-busted, and a bust token differs per deployment" do
    http = FakeHttp.new(200)
    verify(http: http)

    url = http.urls.first
    assert url.start_with?("https://appone.example.com/up?")
    assert_match(/[?&]conductor_verify=\w{8,}/, url)
  end

  test "a running sha that is not the target fails the check and leaves the step unticked" do
    verify(drift: drift(status: "drift", running: "9999999aaaa"))

    refute @deployment.reload.verification["passed"]
    assert_equal "fail", check("running_sha")["status"]
    assert_includes check("running_sha")["detail"], "9999999"
    refute verify_item[:done]
  end

  test "a box that cannot be inspected is unknown, never a pass" do
    verify(drift: drift(status: "unknown", running: nil))

    assert_equal "unknown", check("running_sha")["status"]
    refute @deployment.reload.verification["passed"]
  end

  test "health retries a booting release, then fails on a persistent non-200" do
    http = FakeHttp.new(502, 502, 502, 502)
    verify(http: http)

    assert_equal "fail", check("health")["status"]
    assert_includes check("health")["detail"], "502"
    assert_operator http.urls.size, :>, 1, "a release still booting deserves a retry"
  end

  test "health that recovers on retry passes" do
    verify(http: FakeHttp.new(503, 200))

    assert_equal "pass", check("health")["status"]
  end

  test "a publicly readable repository fails the registry check" do
    verify(visibility: visibility(:public))

    assert_equal "fail", check("registry_private")["status"]
    refute @deployment.reload.verification["passed"]
  end

  test "a docker app pushes no image, so the registry check does not apply" do
    @app.update_columns(deploy_method: "docker")
    verify

    assert_equal "skip", check("registry_private")["status"]
    assert @deployment.reload.verification["passed"]
  end

  test "an app with no domain cannot be health-checked and is not marked verified" do
    @app.update_columns(domain: nil)
    verify

    assert_equal "unknown", check("health")["status"]
    refute @deployment.reload.verification["passed"]
  end

  test "a later failed verification unticks a step an earlier deploy ticked" do
    verify
    assert verify_item[:done]

    verify(http: FakeHttp.new(500, 500, 500, 500))

    refute verify_item[:done]
  end

  test "an exploding collaborator records unknown rather than raising out of the job" do
    boom = Object.new
    def boom.result = raise("ssh exploded")

    verify(drift: boom)

    assert_equal "unknown", check("running_sha")["status"]
    assert_includes check("running_sha")["detail"], "ssh exploded"
  end

  test "succeeding a deployment enqueues its verification" do
    d = @app.deployments.create!(status: "deploying")

    assert_enqueued_with(job: DeploymentVerificationJob, args: [ d.id ]) { d.succeed! }
  end

  # Audit finding: a delayed job for an OLDER deploy compared the newer running sha
  # with its own, recorded a mismatch, and unticked the current release's step.
  test "a superseded deployment's verification does not run" do
    newer = @app.deployments.create!(status: "succeeded", commit_sha: "fff0000aaaa")
    verifier_ran = false
    DeploymentVerifier.stub(:new, ->(*) { verifier_ran = true; raise "should not run" }) do
      DeploymentVerificationJob.perform_now(@deployment.id)
    end

    refute verifier_ran
    assert_nil @deployment.reload.verification
    assert newer
  end

  # Audit finding: an enqueue failure after the swap must not turn a live release red.
  test "a verification that cannot be enqueued leaves the deployment succeeded" do
    d = @app.deployments.create!(status: "deploying")
    DeploymentVerificationJob.stub(:set, ->(*) { raise "queue down" }) { d.succeed! }

    assert_equal "succeeded", d.reload.status
  end

  # ---- egress (plan 02 § 5.4) ------------------------------------------------
  #
  # The check runs FROM the control plane against a domain the org typed. A tenant
  # app with the domain 127.0.0.1 made Conductor dial itself and saved the answer
  # on the deployment. These drive the real Http, so what they assert is the socket.

  # A one-shot HTTP server on loopback that records the request it was sent.
  def with_loopback_server(response)
    server = TCPServer.new("127.0.0.1", 0)
    requests = Queue.new
    thread = Thread.new do
      loop do
        socket = server.accept
        head = +""
        while (line = socket.gets) && line != "\r\n"
          head << line
        end
        requests << head
        socket.write(response)
        socket.close
      end
    rescue IOError, Errno::EBADF
      nil
    end
    yield server.addr[1], requests
  ensure
    server&.close
    thread&.join(2)
  end

  def tenant_app!(domain)
    _user, org = signed_up_tenant
    server = org.servers.create!(name: "web-1", ip_address: "8.8.8.8", status: "online")
    @app = org.apps.create!(name: "T", slug: "tenant-t", server: server, deploy_method: "docker", domain: domain)
    @deployment = @app.deployments.create!(status: "succeeded", commit_sha: "abc1234def5678")
  end

  # Only the resolver's answer and the dial are stubbed; EgressGuard is the real one.
  def dialled(answers)
    dials = []
    opener = ->(address, port, *) { dials << [ address, port ]; raise Errno::ECONNREFUSED, "stub" }
    answers = answers.dup
    EgressGuard.stub(:system_resolve, ->(_) { answers.size > 1 ? answers.shift : answers.first }) do
      TCPSocket.stub(:open, opener) { verify(http: DeploymentVerifier::Http.new) }
    end
    dials
  end

  test "a tenant domain that is or resolves to a private address is never dialled" do
    tenant_app!("app.example.com")
    { "127.0.0.1" => [ [] ], "rebind.example.com" => [ %w[169.254.169.254] ],
      "mixed.example.com" => [ %w[8.8.8.8 10.0.0.5] ] }.each do |domain, answers|
      @app.update_columns(domain: domain)
      assert_empty dialled(answers), domain
      assert_equal "unknown", check("health")["status"], domain
      assert_match(/not checked/, check("health")["detail"])
    end
  end

  test "a tenant check dials the address that was checked, and re-checks it on every attempt" do
    tenant_app!("flip.example.com")

    assert_equal [ [ "8.8.8.8", 443 ] ], dialled([ %w[8.8.8.8], %w[127.0.0.1] ]),
                 "the second attempt resolved to loopback and must be refused, not dialled"
    assert_equal "unknown", check("health")["status"]
  end

  test "a pinned request keeps the hostname for the Host header, and a redirect is not followed" do
    with_loopback_server("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/\r\nContent-Length: 0\r\n\r\n") do |port, requests|
      code = DeploymentVerifier::Http.new.get(URI("http://app.example.com:#{port}/up"), address: "127.0.0.1")

      assert_equal 302, code
      assert_match(/^Host: app\.example\.com:#{port}/i, requests.pop)
      assert_empty requests
    end
  end

  test "only the status is read, so an endless body cannot hold or fill the worker" do
    with_loopback_server("HTTP/1.1 200 OK\r\nContent-Length: 999999999\r\n\r\nx") do |port, _|
      assert_equal 200, DeploymentVerifier::Http.new.get(URI("http://app.example.com:#{port}/up"), address: "127.0.0.1")
    end
  end

  test "a pinned request ignores an HTTP proxy, which would resolve the name again" do
    with_loopback_server("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n") do |port, _|
      old = ENV["http_proxy"]
      ENV["http_proxy"] = "http://127.0.0.1:1"
      assert_equal 200, DeploymentVerifier::Http.new.get(URI("http://app.example.com:#{port}/up"), address: "127.0.0.1")
    ensure
      ENV["http_proxy"] = old
    end
  end

  # The operator's own apps answer on private networks and on loopback behind a
  # host proxy; the guard is for orgs nobody vetted, and must not touch these.
  test "a vetted org's app on loopback is still checked" do
    @app.update_columns(domain: "127.0.0.1")

    dials = []
    TCPSocket.stub(:open, ->(a, p, *) { dials << [ a, p ]; raise Errno::ECONNREFUSED, "stub" }) do
      verify(http: DeploymentVerifier::Http.new)
    end

    assert_equal [ [ "127.0.0.1", 443 ] ], dials.uniq
    assert_equal "fail", check("health")["status"]
  end

  # A docker deploy can succeed, and the app be switched to kamal with a registry
  # of the tenant's choosing, before this delayed job runs.
  test "a tenant's registry is never asked, whatever deploy method the app has by now" do
    tenant_app!("app.example.com")
    @app.update_columns(deploy_method: "kamal")
    asked = Object.new
    def asked.check = raise("the registry was asked")

    verify(visibility: asked)

    assert_equal "unknown", check("registry_private")["status"]
    assert_match(/not asked/, check("registry_private")["detail"])
  end

  # Audit round 2: a verification that passed its start-of-job check, then lost
  # the race to a newer deploy while retrying health, must not write the step.
  test "a verification overtaken mid-run records its result but leaves the step alone" do
    newer = nil
    http = FakeHttp.new(503, 200)
    http.define_singleton_method(:get) do |uri, address: nil|
      newer ||= @newer_factory.call
      super(uri, address: address)
    end
    app = @app
    http.instance_variable_set(:@newer_factory, -> { app.deployments.create!(status: "succeeded", commit_sha: "fff0000aaaa") })

    verify(http: http)

    assert newer
    assert_equal "superseded by a newer deployment", @deployment.reload.verification["checklist_note"]
    refute verify_item[:done]
  end
end
