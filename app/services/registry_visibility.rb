require "net/http"
require "json"
require "timeout"

# Who can read this app's image?
#
# A container image carries the application's source. Pushing one to a public
# repository publishes that source, and nothing in a deploy says so out loud —
# the image name looks the same either way. This asks the registry, about the
# repository the deploy actually pushes to.
#
# TWO QUESTIONS, because one cannot answer it:
#
#   Anonymously — "can anyone list this?"   Only a real tags list says yes.
#   As the deploy credential — "does it exist?"   Asked only after a "no".
#
# The first must be anonymous: a probe that authenticates can only ever answer
# "yes, I can see it", which says nothing about what the world can see. The second
# exists because the first has a blind spot — a private repository and one that
# has never been pushed are the SAME refusal, and the second kind is created by
# this very deploy, with whatever visibility the registry defaults to.
#
# FOUR ANSWERS, and every doubt lands on the last:
#
#   public       a tags list for this repository, served to a caller with no
#                credentials
#   private      refused anonymously, listed for the deploy credential — it exists
#                and the world cannot read it
#   unpublished  refused anonymously, and not confirmed to exist — the push may be
#                what creates it, so nothing can be said about it yet
#   unknown      anything else: the registry did not answer the question
#
# A false "public" stops a deploy that should run; a false "private" publishes
# source under a green tick. So nothing here guesses in either direction.
class RegistryVisibility
  # A repository an anonymous caller can list, per registry Conductor knows faces
  # the internet. It does two jobs.
  #
  # It proves the probe still WORKS. A probe that can see nothing — blocked
  # egress, a proxy answering 401, a token service that changed shape — gets
  # "refused" for every repository, and "refused" is on the way to "private". One
  # blind network and every image on the fleet reads as private, which is the
  # exact failure this exists to prevent.
  #
  # A registry with no entry here can still be found PUBLIC — a tags list served
  # without credentials is a fact anywhere — but it can never be cleared.
  CONTROLS = {
    "registry-1.docker.io" => "library/alpine",
    "ghcr.io"              => "actions/actions-runner"
  }.freeze

  # Seconds for the whole verdict — up to six requests. The caller is a deploy
  # worker, not a web request, but a registry that drips bytes must not be able
  # to hold a deploy for longer than it takes to say "unknown".
  BUDGET = 20
  OPEN_TIMEOUT = 3
  READ_TIMEOUT = 4

  REFUSALS = %w[401 403 404].freeze

  # The OCI distribution error codes that mean "you may not read this" or "there
  # is nothing here by that name". A refusal is one of THESE, said by the
  # registry — not any 401, and not any JSON that happens to have an errors key.
  ACCESS_ERRORS = %w[UNAUTHORIZED DENIED NAME_UNKNOWN].freeze

  # No honest answer to either question is larger than a token. One tag is asked
  # for, so a registry that sends more than this is not answering the question,
  # and reading it to the end is how a worker runs out of memory mid-deploy.
  MAX_BODY = 64 * 1024

  class BodyTooLarge < StandardError; end

  # What the registry said, reduced to what is read from it — and read up to
  # MAX_BODY, never to the end of whatever was sent.
  Answer = Struct.new(:code, :body, :challenge)

  Result = Struct.new(:status, :registry, :repository, :detail, keyword_init: true) do
    def public?      = status == :public
    def private?     = status == :private
    def unpublished? = status == :unpublished
    def unknown?     = status == :unknown
  end

  # `registry` and `repository` are the coordinates the deploy WROTE (see
  # KamalDeployer). Handed in so the question is about the repository Kamal was
  # told to push to, not one worked out a second time — a second derivation
  # answers truthfully about a repository nobody ships to.
  def initialize(app, http: nil, registry: nil, repository: nil, budget: BUDGET)
    @app = app
    @http = http || Net::HTTP
    @registry = registry.presence
    @repository = repository.presence
    @budget = budget
  end

  def check
    # A GRANDFATHERED app (self_describing: false) gets no generated overlay: Kamal
    # reads its image and registry from the repository's own config/deploy.yml,
    # which this check does not read. Without coordinates handed in, anything asked
    # here would be about a derived repository — maybe not the one that deploy
    # pushes to — and a verdict about an unrelated repository is worse than none.
    if coordinates_unknown?
      return result(:unknown, "this app's image coordinates come from its repository's own " \
                              "config/deploy.yml, which this check does not read — visibility unverified")
    end

    Timeout.timeout(@budget) { verdict }
  rescue Timeout::Error
    result(:unknown, "#{registry_host} did not answer within #{@budget}s — visibility unverified")
  rescue BodyTooLarge
    result(:unknown, "#{registry_host} answered with more than #{MAX_BODY} bytes, which is not an " \
                     "answer to this question — visibility unverified")
  rescue StandardError => e
    result(:unknown, "#{registry_host} unreachable (#{e.class}) — visibility unverified")
  end

  private

  def verdict
    status, detail = anonymous_listing(repository)

    case status
    when :listed  then listed_verdict
    when :refused then refused_verdict(detail)
    else result(:unknown, detail)
    end
  end

  # A tags list served to a caller with no credentials is the fact, on any
  # registry. What Conductor cannot know about a registry it has no control
  # repository for is how far "anyone who can reach it" extends — so it says
  # exactly what it saw, and the way to acknowledge a registry that is open on
  # purpose (inside a private network) is the same one as for a public image.
  def listed_verdict
    if control.nil?
      return result(:public,
                    "#{reference} can be listed without credentials from Conductor's network — the " \
                    "image, and the source baked into it, is readable by anyone who can reach " \
                    "#{registry_host}. If that registry is deliberately open and only reachable " \
                    "privately, #{ImageVisibilityGate::PUBLIC_ACK}=true acknowledges it")
    end

    result(:public, "#{reference} can be listed by an anonymous caller — the image, " \
                    "and the source baked into it, is published")
  end

  # "Refused" is only evidence if this probe can still recognise something that
  # IS published — and even then it says "not readable", never "exists".
  def refused_verdict(detail)
    if control.nil?
      return result(:unknown,
                    "#{reference} answered #{detail}, but Conductor has no control repository for " \
                    "#{registry_host}, so it cannot tell a private repository from a probe that " \
                    "can see nothing at all")
    end

    control_status, control_detail = anonymous_listing(control)
    unless control_status == :listed
      return result(:unknown,
                    "#{reference} answered #{detail}, and the control repository #{control} could " \
                    "not be listed either (#{control_detail}) — this probe cannot currently see a " \
                    "repository that is known to be public, so it cannot clear anything")
    end

    existence_verdict(detail)
  end

  def existence_verdict(detail)
    confirmed, why = listed_for_deploy_credential?

    if confirmed
      result(:private, "#{reference} is not listable by an anonymous caller (#{detail}), and the " \
                       "deploy credential can list it — it exists and is private")
    else
      result(:unpublished,
             "#{reference} is not readable by anyone yet (#{detail}), and #{why}. If it does not " \
             "exist, the registry creates it on this push with the namespace's default visibility — " \
             "which on a personal namespace is usually public")
    end
  end

  # ── the anonymous question ────────────────────────────────────────────────

  # [:listed | :refused | :unknown, detail]
  #
  # Listing tags is the cheapest question that separates public from private, and
  # it needs no tag or digest. One tag is asked for: the answer wanted is whether
  # there IS an answer, not what is in it.
  def anonymous_listing(repo)
    outcome, value = token_for(repo)

    # The listing is asked whatever the token service said. Being SERVED a tags
    # list is a fact however the caller arrived — a registry with no token
    # service, or one whose token service is down, can still be wide open.
    status, detail = classify(list_tags(repo, outcome == :issued ? value : nil), repo)
    return [ status, detail ] if outcome == :issued || status == :listed

    # Not served, and no token was presented. If the token service itself said
    # "no" in the registry's own words, that is the refusal. Otherwise nothing
    # was learned: every registry refuses a caller who arrives without the token
    # it failed to hand out, public repository or not.
    outcome == :refused ? [ :refused, value ] : [ :unknown, value ]
  end

  def classify(res, repo)
    if tags_list_for?(res, repo)
      [ :listed, res.code ]
    elsif refusal?(res)
      [ :refused, res.code ]
    elsif REFUSALS.include?(res.code)
      # The status of a refusal without the substance of one: a proxy's error
      # page, or a registry rejecting the TOKEN rather than the caller. Neither
      # says anything about who may read the repository.
      [ :unknown, "#{registry_host} answered #{res.code}, but not as a registry refusing access to #{repo}" ]
    elsif res.code.start_with?("2")
      # A maintenance page, a captive portal, an empty success. It is not a
      # registry saying "here are the tags", so it is not evidence of anything.
      [ :unknown, "#{registry_host} answered #{res.code} without a tags list for #{repo}" ]
    else
      [ :unknown, "#{registry_host} answered #{res.code}" ]
    end
  end

  def tags_list_for?(res, repo)
    return false unless res.code == "200"

    body = parse(res.body)
    return false unless body.is_a?(Hash) && body["name"].to_s.casecmp?(repo) && body.key?("tags")

    tags = body["tags"]
    tags.nil? || (tags.is_a?(Array) && tags.all?(String))
  end

  # A refusal is a registry's own error document, about access — not merely a
  # 401, and not merely JSON. Every entry must be one of the access errors.
  #
  # And it must not be about the TOKEN. "Your token is invalid" comes back with
  # the same status and, on Docker Hub, the very same body as "you may not read
  # this"; only the challenge tells them apart. A rejected token is a broken
  # question, and a broken question followed by a healthy control would
  # otherwise read as "private".
  def refusal?(res)
    return false unless REFUSALS.include?(res.code)

    errors = parse(res.body).then { |body| body.is_a?(Hash) ? body["errors"] : nil }
    return false unless errors.is_a?(Array) && errors.any?
    return false unless errors.all? { |error| error.is_a?(Hash) && ACCESS_ERRORS.include?(error["code"]) }
    return false if res.challenge.to_s.match?(/invalid_token/i)

    errors.none? { |error| error["message"].to_s.match?(/invalid.token/i) }
  end

  def parse(body)
    JSON.parse(body.to_s)
  rescue JSON::ParserError
    nil
  end

  # ── the credentialed question ─────────────────────────────────────────────

  # Does the repository exist, as far as the credential this app deploys with can
  # tell? Only "yes" is an answer. Everything else — no credential, a refused
  # token, a 401 — leaves existence unconfirmed, and says why.
  def listed_for_deploy_credential?
    username = env["KAMAL_REGISTRY_USERNAME"].to_s
    password = env["KAMAL_REGISTRY_PASSWORD"].to_s
    if username.blank? || password.blank?
      return [ false, "Conductor holds no registry credential for this app to confirm that it exists" ]
    end

    outcome, value = token_for(repository, username: username, password: password)
    unless outcome == :issued
      return [ false, "the deploy credential was not given a token to look " \
                      "(#{outcome == :failed ? value : "refused #{value}"})" ]
    end

    res = list_tags(repository, value)
    return [ true, nil ] if tags_list_for?(res, repository)

    [ false, "the deploy credential cannot list it either (#{res.code})" ]
  end

  # ── transport ─────────────────────────────────────────────────────────────

  # [:issued, token] | [:refused, code] | [:failed, detail]
  #
  # A REFUSED token is part of the answer — but only when it is the registry's
  # own error document, the same test a refused listing has to pass. Anything
  # else (a 503, a proxy's 403 page, a 200 with no token in it) is a FAILED
  # request, which is not an answer at all and must not be allowed to turn into
  # one: followed by the registry's ordinary refusal of a tokenless caller, it
  # looks exactly like "private".
  #
  # Basic auth goes to the registry's own token service and nowhere else, and the
  # password never leaves this method.
  def token_for(repo, username: nil, password: nil)
    uri = URI(RegistryEndpoints.token_url(registry_host, repo))
    req = Net::HTTP::Get.new(uri)
    req.basic_auth(username, password) if username && password

    res = request(uri, req)
    return [ :refused, res.code ] if refusal?(res)
    return [ :failed, "#{uri.host} answered #{res.code} to a token request" ] unless res.code == "200"

    token = parse_token(res.body)
    token ? [ :issued, token ] : [ :failed, "#{uri.host} answered 200 to a token request without a usable token" ]
  rescue StandardError => e
    # A token service that cannot be reached is a failed request like any other,
    # and the listing is still worth asking — it may need no token at all.
    [ :failed, "#{uri&.host || registry_host} could not be asked for a token (#{e.class})" ]
  end

  def parse_token(body)
    parsed = parse(body)
    return nil unless parsed.is_a?(Hash)

    [ parsed["token"], parsed["access_token"] ].find { |token| token.is_a?(String) && token.present? }
  end

  def list_tags(repo, token)
    uri = URI("https://#{api_host}/v2/#{repo}/tags/list?n=1")
    req = Net::HTTP::Get.new(uri)
    req["Authorization"] = "Bearer #{token}" if token
    request(uri, req)
  end

  # One retry, stated rather than inherited: a connection reset on the way to a
  # registry is common, and "unknown" lets a deploy through, so a public
  # repository should not escape on one dropped packet. More than one buys
  # nothing the budget would let it use. And the body is read in pieces so that
  # reading can STOP — `response.body` reads to the end.
  def request(uri, req)
    @http.start(uri.host, uri.port, use_ssl: true, open_timeout: OPEN_TIMEOUT,
                read_timeout: READ_TIMEOUT, max_retries: 1) do |http|
      body = +""
      response = http.request(req) do |incoming|
        incoming.read_body do |chunk|
          body << chunk
          raise BodyTooLarge if body.bytesize > MAX_BODY
        end
      end
      Answer.new(response.code, body, response["WWW-Authenticate"])
    end
  end

  # ── coordinates ───────────────────────────────────────────────────────────

  def coordinates_unknown?
    return false if @registry && @repository

    @app.respond_to?(:self_describing?) && !@app.self_describing?
  end

  def env = @env ||= @app.env_hash
  def config = @config ||= KamalConfig.new(@app)

  def repository    = @repository || config.image_repository
  def registry_host = @registry || config.image_registry
  def api_host      = RegistryEndpoints.api_host(registry_host)
  def control       = CONTROLS[api_host]
  def reference     = "#{registry_host}/#{repository}"

  def result(status, detail)
    Result.new(status: status, registry: registry_host, repository: repository, detail: detail)
  end
end
