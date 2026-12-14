require "test_helper"

# Who can read this app's image? Two questions, asked of the registry in order:
#
#   1. ANONYMOUSLY — can anyone list it? Only a real tags list says yes.
#   2. WITH THE DEPLOY CREDENTIAL — does it exist at all? Asked only once the
#      anonymous answer is "no", because anonymously a private repository and one
#      that has never been pushed are the same refusal.
#
# The credential can never be the answer to question 1: a probe that authenticates
# can only say "yes, I can see it", which is not what the world can see.
class RegistryVisibilityTest < ActiveSupport::TestCase
  # A registry's reply, as much of Net::HTTPResponse as the prober reads: a
  # status, headers, and a body that arrives in pieces.
  class Reply
    attr_reader :code, :body

    def initialize(code, body, headers = {}) = (@code, @body, @headers = code.to_s, body, headers)
    def [](name) = @headers[name]
    def read_body = @body.to_s.scan(/.{1,1024}/m).each { |chunk| yield chunk }
  end

  # Speaks just enough of Net::HTTP for the prober, and records every request so
  # a test can assert what was asked, of whom, and with which credential.
  class FakeHttp
    attr_reader :requests, :options

    def initialize(&responder) = (@responder, @requests, @options = responder, [], [])

    def start(host, _port, **options)
      @options << options
      yield Session.new(host, @responder, @requests)
    end

    Session = Struct.new(:host, :responder, :requests) do
      def request(req)
        requests << { host: host, path: req.path, authorization: req["Authorization"] }
        responder.call(req, host).tap { |reply| yield reply if block_given? }
      end
    end
  end

  CONTROL = "library/alpine".freeze

  def tags_list(repo, tags: [ "1.0" ]) = Reply.new(200, { "name" => repo, "tags" => tags }.to_json)
  def refusal(code = 401) = Reply.new(code, { "errors" => [ { "code" => "UNAUTHORIZED" } ] }.to_json)
  def token(value) = Reply.new(200, { "token" => value }.to_json)

  def token_request?(req) = req.path.start_with?("/token")
  def credentialed?(req) = req["Authorization"].to_s.start_with?("Basic ")
  def repo_of(req) = req.path[%r{/v2/(.+)/tags/list}, 1]

  # A registry described by what each kind of caller may list. The control
  # repository is public unless a test says otherwise; every token request is
  # answered, with a different token for a caller who presented the credential.
  def registry(anonymous: [ CONTROL ], credential: [])
    FakeHttp.new do |req, _host|
      next token(credentialed?(req) ? "member" : "anon") if token_request?(req)

      repo = repo_of(req)
      allowed = req["Authorization"] == "Bearer member" ? credential + anonymous : anonymous
      allowed.include?(repo) ? tags_list(repo) : refusal
    end
  end

  setup do
    user = User.create!(email: "rv@example.com")
    @org = Organization.create_for(user, name: "RV")
    server = @org.servers.create!(name: "box", status: "online", ip_address: "203.0.113.30")
    @app = @org.apps.create!(name: "Vis App", slug: "vis-app", server: server, deploy_method: "kamal")
    @app.env_variables.create!(key: "KAMAL_REGISTRY_SERVER", value: "docker.io")
    @app.env_variables.create!(key: "KAMAL_REGISTRY_USERNAME", value: "amember")
    @app.env_variables.create!(key: "KAMAL_REGISTRY_PASSWORD", value: "dckr_secret", secret: true)
  end

  def check(http, **) = RegistryVisibility.new(@app, http: http, **).check

  # ── public ────────────────────────────────────────────────────────────────

  test "a repository an anonymous caller can list is public" do
    result = check(registry(anonymous: [ CONTROL, "amember/vis-app" ]))

    assert_equal :public, result.status
    assert result.public?
    assert_equal "amember/vis-app", result.repository
    assert_equal "docker.io", result.registry
  end

  test "a public verdict needs no control and no credential" do
    http = registry(anonymous: [ CONTROL, "amember/vis-app" ])

    check(http)

    assert(http.requests.none? { |r| r[:path].include?(CONTROL) })
    assert(http.requests.none? { |r| r[:authorization].to_s.start_with?("Basic ") })
  end

  # A maintenance page, a captive portal and an empty success are all "200". None
  # of them is a registry saying "here are the tags", and accusing an app of
  # publishing its source on the strength of one blocks a private deploy.
  test "a success that is not a tags list for this repository is unknown, not public" do
    [ Reply.new(200, "<html>Maintenance</html>"),
      Reply.new(204, ""),
      Reply.new(200, { "name" => "someone/else", "tags" => [ "1" ] }.to_json),
      Reply.new(200, { "tags" => [ "1" ] }.to_json),
      Reply.new(200, [ "1.0" ].to_json) ].each do |reply|
      http = FakeHttp.new { |req, _| token_request?(req) ? token("anon") : reply }

      assert_equal :unknown, check(http).status, "#{reply.code} #{reply.body[0, 30]} must not read as public"
    end
  end

  test "a tags list that does not hold tags is not a tags list" do
    reply = Reply.new(200, { "name" => "amember/vis-app", "tags" => [ { "not" => "a tag" } ] }.to_json)
    http = FakeHttp.new { |req, _| token_request?(req) ? token("anon") : reply }

    assert_equal :unknown, check(http).status
  end

  test "an empty public repository is still public" do
    http = FakeHttp.new do |req, _|
      token_request?(req) ? token("anon") : tags_list(repo_of(req), tags: nil)
    end

    assert_equal :public, check(http).status
  end

  # ── private ───────────────────────────────────────────────────────────────

  test "refused anonymously but listed by the deploy credential is private" do
    result = check(registry(credential: [ "amember/vis-app" ]))

    assert_equal :private, result.status
    assert result.private?
    assert_not result.public?
  end

  # ── unpublished: the case the anonymous answer alone gets wrong ───────────

  # Anonymously, "private" and "never pushed" are one refusal. A deploy that is
  # about to CREATE the repository — a first deploy, or the first after its
  # namespace changed — must not be told the image is private: the registry picks
  # the visibility on that push, and a personal namespace picks public.
  test "refused anonymously and not confirmed by the deploy credential is unpublished, not private" do
    result = check(registry)

    assert_equal :unpublished, result.status
    assert result.unpublished?
    assert_not result.private?
    assert_match(/creates it/, result.detail)
  end

  test "it is the destination that must exist, whatever the app has deployed before" do
    @app.update!(deployed_at: 1.year.ago)
    @app.env_variables.create!(key: "KAMAL_IMAGE_NAMESPACE", value: "neworg")

    result = check(registry(credential: [ "amember/vis-app" ]))

    assert_equal "neworg/vis-app", result.repository
    assert_equal :unpublished, result.status
  end

  test "with no registry credential to confirm it exists, a refused repository is unpublished" do
    @app.env_variables.find_by!(key: "KAMAL_REGISTRY_PASSWORD").destroy
    http = registry(credential: [ "amember/vis-app" ])

    result = check(http)

    assert_equal :unpublished, result.status
    assert_match(/no registry credential/, result.detail)
    assert(http.requests.none? { |r| r[:authorization].to_s.start_with?("Basic ") })
  end

  # ── unknown: nothing here may guess ───────────────────────────────────────

  # The false clear: the token service hiccups for THIS repository, the registry
  # then refuses the tokenless request as it would for anyone, and a healthy
  # control makes that refusal look like a verdict. It is not one — nothing was
  # asked on the app's behalf.
  test "a token service failure for the repository is unknown, even when the control is healthy" do
    http = FakeHttp.new do |req, _|
      if token_request?(req)
        req.path.include?("amember/vis-app") ? Reply.new(503, "") : token("anon")
      else
        repo_of(req) == CONTROL ? tags_list(CONTROL) : refusal
      end
    end

    result = check(http)

    assert_equal :unknown, result.status
    assert_match(/503/, result.detail)
  end

  # Docker Hub answers a REJECTED TOKEN with the same status and the same body as
  # "you may not read this". Only the challenge header tells them apart — and a
  # rejected token followed by a healthy control and a healthy credential would
  # read as "private" for a repository nobody was ever actually asked about.
  test "a rejected token is a broken question, not a refusal — even when everything else is healthy" do
    rejected = Reply.new(401, { "errors" => [ { "code" => "UNAUTHORIZED" } ] }.to_json,
                         "WWW-Authenticate" => 'Bearer realm="https://auth.docker.io/token",error="invalid_token"')
    http = FakeHttp.new do |req, _|
      next token(credentialed?(req) ? "member" : "anon") if token_request?(req)

      repo = repo_of(req)
      next tags_list(repo) if repo == CONTROL || req["Authorization"] == "Bearer member"

      rejected
    end

    result = check(http)

    assert_equal :unknown, result.status
    assert_not result.private?
  end

  test "a registry that words a rejected token in the body is read the same way" do
    @app.env_variables.find_by!(key: "KAMAL_REGISTRY_SERVER").update!(value: "ghcr.io")
    rejected = Reply.new(403, { "errors" => [ { "code" => "DENIED", "message" => "invalid token" } ] }.to_json)
    http = FakeHttp.new { |req, _| token_request?(req) ? token("anon") : rejected }

    assert_equal :unknown, check(http).status
  end

  # A proxy's error page has a refusal's status and none of its substance.
  test "a refusal that is not a registry's own error document is unknown" do
    [ Reply.new(403, "<html>Forbidden</html>"), Reply.new(404, ""), Reply.new(401, "{}"),
      Reply.new(403, { "errors" => [ "upstream unavailable" ] }.to_json),
      Reply.new(401, { "errors" => [ { "code" => "TOOMANYREQUESTS" } ] }.to_json) ].each do |reply|
      http = FakeHttp.new do |req, _|
        next token(credentialed?(req) ? "member" : "anon") if token_request?(req)

        repo = repo_of(req)
        repo == CONTROL || req["Authorization"] == "Bearer member" ? tags_list(repo) : reply
      end

      assert_equal :unknown, check(http).status, "#{reply.code} #{reply.body[0, 20]} must not clear anything"
    end
  end

  test "a token that is not a string is not a token" do
    http = FakeHttp.new do |req, _|
      token_request?(req) ? Reply.new(200, { "token" => { "nested" => "x" } }.to_json) : refusal
    end

    assert_equal :unknown, check(http).status
  end

  # A 403 PAGE from in front of the token service is not the registry refusing.
  # Followed by the registry's ordinary "you need a token", a healthy control and
  # a healthy credential, it would read as "private" for a public repository.
  test "a token refusal that is not the registry's own is a failure, and clears nothing" do
    http = FakeHttp.new do |req, _|
      if token_request?(req)
        next token("member") if credentialed?(req)

        req.path.include?("amember/vis-app") ? Reply.new(403, "<html>Forbidden</html>") : token("anon")
      else
        repo = repo_of(req)
        repo == CONTROL || req["Authorization"] == "Bearer member" ? tags_list(repo) : refusal
      end
    end

    result = check(http)

    assert_equal :unknown, result.status
    assert_match(/403/, result.detail)
  end

  test "a token service that answers success with no token is unknown" do
    http = FakeHttp.new do |req, _|
      token_request?(req) ? Reply.new(200, "{}") : refusal
    end

    assert_equal :unknown, check(http).status
  end

  # Some registries refuse at the token service instead of at the listing. That
  # is a refusal, not a failure — and the control goes through the same door, so
  # a token service that refuses everyone is caught there.
  test "a token service that refuses an anonymous caller is a refusal, settled by the control" do
    @app.env_variables.find_by!(key: "KAMAL_REGISTRY_SERVER").update!(value: "ghcr.io")
    control = RegistryVisibility::CONTROLS.fetch("ghcr.io")
    http = FakeHttp.new do |req, _|
      if token_request?(req)
        next token("member") if credentialed?(req)

        req.path.include?(control) ? token("anon") : refusal(403)
      else
        repo = repo_of(req)
        listable = repo == control || req["Authorization"] == "Bearer member"
        listable ? tags_list(repo) : refusal
      end
    end

    assert_equal :private, check(http).status
  end

  test "a probe that cannot see a known-public repository clears nothing" do
    result = check(registry(anonymous: [], credential: [ "amember/vis-app" ]))

    assert_equal :unknown, result.status
    assert_match(/control/, result.detail)
  end

  test "a control that answers success without a tags list clears nothing" do
    http = FakeHttp.new do |req, _|
      next token("anon") if token_request?(req)

      repo_of(req) == CONTROL ? Reply.new(200, "<html>ok</html>") : refusal
    end

    assert_equal :unknown, check(http).status
  end

  test "an unreachable registry is unknown and never raises into the deploy" do
    http = FakeHttp.new { |_req, _| raise Errno::ECONNREFUSED }

    result = check(http)

    assert_equal :unknown, result.status
    assert_match(/unreachable/, result.detail)
  end

  test "an unexpected status is unknown rather than either answer" do
    http = FakeHttp.new { |req, _| token_request?(req) ? token("anon") : Reply.new(500, "") }

    assert_equal :unknown, check(http).status
  end

  # ── a registry Conductor has no control repository for ───────────────────

  # A tags list served without credentials is a fact on any registry, so it is
  # reported — with exactly what was seen, and how to acknowledge a registry that
  # is open on purpose. What such a registry can never be is CLEARED.
  test "on a registry with no control, an open listing is public and says what was seen" do
    @app.env_variables.find_by!(key: "KAMAL_REGISTRY_SERVER").update!(value: "registry.example.test")

    result = check(registry(anonymous: [ "amember/vis-app" ]))

    assert_equal :public, result.status
    assert_match(/from Conductor's network/, result.detail)
    assert_match(/IMAGE_MAY_BE_PUBLIC=true/, result.detail)
  end

  test "on a registry with no control, a refusal clears nothing" do
    @app.env_variables.find_by!(key: "KAMAL_REGISTRY_SERVER").update!(value: "registry.example.test")

    assert_equal :unknown, check(registry(anonymous: [], credential: [ "amember/vis-app" ])).status
  end

  # However the token service answers, the listing is still asked: being SERVED
  # a tags list is a fact, and no answer about tokens can make it not one.
  test "an open listing is public even when the token service refuses or cannot be reached" do
    @app.env_variables.find_by!(key: "KAMAL_REGISTRY_SERVER").update!(value: "registry.example.test")
    refusing = FakeHttp.new { |req, _| token_request?(req) ? refusal(403) : tags_list(repo_of(req)) }
    unreachable = FakeHttp.new do |req, _|
      raise Errno::ECONNREFUSED if token_request?(req)

      tags_list(repo_of(req))
    end

    assert_equal :public, check(refusing).status
    assert_equal :public, check(unreachable).status
  end

  test "a registry with no token service at all is still asked, and an open one is public" do
    @app.env_variables.find_by!(key: "KAMAL_REGISTRY_SERVER").update!(value: "registry.example.test")
    http = FakeHttp.new do |req, _|
      token_request?(req) ? Reply.new(404, "404 page not found") : tags_list(repo_of(req))
    end

    assert_equal :public, check(http).status
  end

  test "a grandfathered app is unknown and nothing is probed" do
    @app.update_column(:self_describing, false)
    http = registry(anonymous: [ CONTROL, "amember/vis-app" ])

    result = check(http)

    assert_equal :unknown, result.status
    assert_empty http.requests
  end

  # ── what is asked, of whom ────────────────────────────────────────────────

  test "the repository asked about is the one handed in, not one derived again" do
    http = registry(anonymous: [ CONTROL, "written/in-the-overlay" ])

    result = check(http, registry: "docker.io", repository: "written/in-the-overlay")

    assert_equal :public, result.status
    assert_equal "written/in-the-overlay", result.repository
  end

  test "the anonymous question never carries the app's credential" do
    http = registry(credential: [ "amember/vis-app" ])

    check(http)

    anonymous_listing = http.requests.find { |r| r[:path].include?("/v2/amember/vis-app/") }
    assert_equal "Bearer anon", anonymous_listing[:authorization]
  end

  test "the credential is only ever presented to the registry's own token service" do
    http = registry(credential: [ "amember/vis-app" ])

    check(http)

    basic = http.requests.select { |r| r[:authorization].to_s.start_with?("Basic ") }
    assert_equal [ "auth.docker.io" ], basic.map { |r| r[:host] }.uniq
    assert(basic.all? { |r| r[:path].start_with?("/token") })
  end

  test "docker hub is asked on its own api host, one tag at a time" do
    http = registry(credential: [ "amember/vis-app" ])

    check(http)

    listing = http.requests.find { |r| r[:path].include?("/tags/list") }
    assert_equal "registry-1.docker.io", listing[:host]
    assert_match(/[?&]n=1\b/, listing[:path])
  end

  # ── it cannot hold a deploy hostage ───────────────────────────────────────

  # One dropped packet must not turn "public" into "unknown", which lets the
  # deploy through. One retry — chosen, not inherited — and the budget caps it.
  test "each request may be retried once, and no more" do
    http = registry(credential: [ "amember/vis-app" ])

    check(http)

    assert(http.options.all? { |o| o[:max_retries] == 1 })
  end

  test "an answer far larger than the question is abandoned, not read to the end" do
    huge = Reply.new(200, "x" * (RegistryVisibility::MAX_BODY * 4))
    received = 0
    huge.define_singleton_method(:read_body) do |&block|
      @body.scan(/.{1,4096}/m).each { |chunk| received += chunk.bytesize; block.call(chunk) }
    end
    http = FakeHttp.new { |req, _| token_request?(req) ? token("anon") : huge }

    result = check(http)

    assert_equal :unknown, result.status
    assert_match(/more than/, result.detail)
    assert_operator received, :<=, RegistryVisibility::MAX_BODY + 4096
  end

  test "a registry that never answers costs one bounded wait, and is unknown" do
    http = FakeHttp.new { |_req, _| sleep 5 }

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = check(http, budget: 0.2)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_equal :unknown, result.status
    assert_match(/did not answer/, result.detail)
    assert_operator elapsed, :<, 2
  end
end
