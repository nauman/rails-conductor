require "test_helper"

# Saving a domain makes its route on a kamal-proxy server, with no deploy.
class DomainRouteTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  CONTAINER = "1a2b3c4d5e6f".freeze
  FULL_ID = "#{CONTAINER}#{"0" * 52}".freeze
  # `kamal-proxy ls` as v0.10.5 prints it.
  HEADER = "\e[3;94mService\e[0m  \e[3;94mHost\e[0m  \e[3;94mPath\e[0m  \e[3;94mTarget\e[0m  \e[3;94mState\e[0m  \e[3;94mTLS\e[0m\n".freeze

  UNHEALTHY = "Error: target failed to become healthy within configured timeout (30s)".freeze

  # A box: its routes change as kamal-proxy's would.
  class Box
    attr_reader :routes, :commands
    attr_accessor :running, :refuse, :refuse_path, :list_fails, :on_deploy, :on_inspect, :on_list, :on_containers, :all_ids, :inspect_answer, :remove_fails, :others

    def initialize(routes = {})
      @routes = routes # host => [ service, target ]
      @commands = []
      @running = true
    end

    def execute_with_status(cmd)
      @commands << cmd
      case cmd
      when /kamal-proxy ls/
        return bad("no such container") if list_fails
        on_list&.call
        ok(HEADER + routes.map { |host, (service, target)| "#{service}  #{host}  /  #{target}  running  yes\n" }.join)
      when /docker ps -a .*label=conductor.infra_revision.*Label "service"/ then ok(others.to_s)
      when /docker ps -a .*label=conductor.infra_revision/ then ok("#{FULL_ID} app-1-r1-abc\n")
      when /docker ps -a --no-trunc --format/
        on_containers&.call
        ok(all_ids || "#{FULL_ID} app-1-r1-abc\n#{"f" * 64} abcdef123456\n")
      when /docker inspect/
        on_inspect&.call
        return inspect_answer if inspect_answer
        ok(running ? "true\n" : "false\n")
      when /kamal-proxy deploy (\S+) --host (\S+) --target (\S+)/
        return bad(refuse || UNHEALTHY) if refuse || (refuse_path && cmd.include?("--health-check-path #{refuse_path}"))
        routes[$2.delete("\\")] = [ $1, $3 ]
        on_deploy&.call
        ok
      when /kamal-proxy remove (\S+)/
        return bad("Error: connection lost") if remove_fails
        routes.reject! { |_, (service, _)| service == $1 }
        ok
      else raise "unexpected: #{cmd}"
      end
    end

    def ok(out = "") = { success: true, output: out, stderr: "" }
    def bad(err) = { success: false, output: "", stderr: err }
  end

  setup do
    user = User.create!(email: "route@example.com")
    @org = Organization.create_for(user, name: "Acme")
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "192.0.2.9", ssh_key: key, ssh_user: "deploy", edge_type: "kamal_proxy")
    @app = @org.apps.create!(name: "shop", server: @server, deploy_method: "docker", container_id: CONTAINER, health_check_path: "/healthz")
  end

  def route(box, dns: ->(_) { nil }) = DomainRoute.new(App.find(@app.id), ssh: box, dns: dns).call

  test "saving a domain on a running app routes it, over HTTPS, with the app's own health check" do
    assert_enqueued_with(job: DomainRouteJob) { @app.update!(domain: "shop.example.com") }
    assert_equal "pending", @app.route_status

    box = Box.new
    assert route(box).ok?
    assert_equal({ "shop.example.com" => [ "shop-example-com", "#{CONTAINER}:3000" ] }, box.routes)
    deploy = box.commands.grep(/proxy deploy/).sole
    assert_match(/--tls/, deploy)
    assert_match(%r{--health-check-path /healthz}, deploy)
    assert_equal %w[live shop.example.com], @app.reload.values_at(:route_status, :routed_domain)
  end

  test "an app whose edge Conductor does not route this way is left alone" do
    @server.update!(edge_type: "caddy")
    assert_no_enqueued_jobs(only: DomainRouteJob) { @app.reload.update!(domain: "shop.example.com") }
    assert_nil @app.route_status
  end

  test "changing the domain takes the old route away once the new one works" do
    @app.update!(domain: "old.example.com")
    box = Box.new
    route(box)
    @app.reload.update!(domain: "new.example.com")
    assert route(box).ok?
    assert_equal [ "new.example.com" ], box.routes.keys
  end

  test "a route from a deploy before this existed is taken away too" do
    @app.update_columns(domain: "old.example.com")
    box = Box.new("old.example.com" => [ "old-example-com", "#{CONTAINER}:3000" ])
    @app.reload.update!(domain: "new.example.com")
    route(box)
    assert_equal [ "new.example.com" ], box.routes.keys
  end

  test "a new domain that cannot be routed leaves the old one working, and says why" do
    @app.update!(domain: "old.example.com")
    box = Box.new
    route(box)
    @app.reload.update!(domain: "new.example.com")
    box.refuse = "Error: target failed to become healthy within configured timeout (30s)"
    result = route(box)
    assert_equal :failed, result.status
    assert_match(%r{at /healthz on port 3000}, result.detail)
    assert_equal [ "old.example.com" ], box.routes.keys

    box.refuse = nil
    route(box)
    assert_equal [ "new.example.com" ], box.routes.keys, "the old route is still remembered"
  end

  test "clearing the domain takes its route away" do
    @app.update!(domain: "old.example.com")
    box = Box.new
    route(box)
    @app.reload.update!(domain: "")
    route(box)
    assert_empty box.routes
    assert_equal [ nil, nil ], @app.reload.values_at(:route_status, :routed_domain)
  end

  # The deploy came before the route job: it routed the new domain only, and removed the
  # container that the old one still points at.
  test "an old domain whose container a deploy has removed is taken away, a stopped one of others is not" do
    @app.update!(domain: "old.example.com")
    @app.update_columns(domain: "new.example.com", routed_domain: "old.example.com")
    box = Box.new("old.example.com" => [ "old-example-com", "0123456789ab:3000" ])
    assert route(box).ok?
    assert_equal [ "new.example.com" ], box.routes.keys

    [ "ffffffffffff:80", "blog-web:80", "abcdef123456:80" ].each do |target|
      @app.update_columns(routed_domain: "old.example.com")
      others = Box.new("old.example.com" => [ "blog", target ])
      route(others)
      assert_includes others.routes.keys, "old.example.com", target
    end
  end

  test "a container that starts while the routes are read is not taken for one that is gone" do
    @app.update_columns(domain: "new.example.com", routed_domain: "old.example.com")
    box = Box.new("old.example.com" => [ "blog", "0123456789ab:80" ])
    box.on_list = -> { box.all_ids = "#{FULL_ID}\n0123456789ab#{"0" * 52}\n" }
    route(box)
    assert_includes box.routes.keys, "old.example.com"

    @app.update_columns(routed_domain: "old.example.com")
    box.on_list = -> { box.all_ids = "" }
    assert_equal :failed, route(box).status
    assert_includes box.routes.keys, "old.example.com"
    assert_equal %w[new.example.com old.example.com], @app.reload.routed_domains, "it is still to be taken away"
  end

  # The other site is deployed between the two looks: its route moves to a new container and
  # the old one is deleted. The route that was read says a container that is gone by then.
  test "an old domain whose site changes containers meanwhile keeps its route" do
    { "moved on" => ->(box) { box.routes["old.example.com"] = [ "blog", "eeeeeeeeeeee:80" ] },
      "not to be read again" => ->(box) { box.list_fails = true } }.each do |what, meanwhile|
      @app.update_columns(domain: "new.example.com", routed_domain: "old.example.com")
      box = Box.new("old.example.com" => [ "blog", "0123456789ab:80" ])
      box.on_containers = -> { meanwhile.(box) }
      route(box)
      assert_includes box.routes.keys, "old.example.com", what
      assert_empty box.commands.grep(/kamal-proxy remove/), what
    end
    assert_equal "failed", @app.reload.route_status
    assert_equal %w[new.example.com old.example.com], @app.routed_domains, "nobody could tell, so it is still to be looked at"
  end

  test "a hostname that something else serves is never taken over or taken away" do
    foreign = { "shop.example.com" => [ "blog-web", "ffffffffffff:80" ] }
    @app.update!(domain: "shop.example.com")
    box = Box.new(foreign.dup)
    assert_equal :failed, route(box).status
    assert_equal foreign, box.routes
    assert_match(/already used/, @app.reload.route_detail)

    @app.update_columns(routed_domain: "shop.example.com")
    @app.reload.update!(domain: "")
    route(box)
    assert_equal foreign, box.routes
  end

  test "a route that serves more hostnames is left alone" do
    shared = { "shop.example.com,www.example.com" => [ "shop-web", "#{CONTAINER}:3000" ] }
    @app.update!(domain: "www.example.com")
    box = Box.new(shared.dup)
    assert_equal :failed, route(box).status
    assert_equal shared, box.routes
  end

  test "a proxy that cannot be read stops everything" do
    @app.update!(domain: "shop.example.com")
    box = Box.new
    box.list_fails = true
    assert_equal :failed, route(box).status
    assert_empty box.commands.grep(/proxy (deploy|remove)/)
  end

  test "an app that is not running waits for its deploy" do
    @app.update!(domain: "shop.example.com")
    box = Box.new
    box.running = false
    assert_equal :waiting, route(box).status
    assert_empty box.routes
  end

  test "a server that does not answer costs the app nothing, a container that is gone does" do
    old = { "old.example.com" => [ "old-example-com", "#{CONTAINER}:3000" ] }
    @app.update_columns(domain: "new.example.com", routed_domain: "old.example.com")
    [ { success: false, output: nil, stderr: "Connection timed out" }, { success: true, output: "", stderr: "" } ].each do |answer|
      box = Box.new(old.dup)
      box.inspect_answer = answer
      assert_equal :failed, route(box).status
      assert_equal old, box.routes
      assert_equal "old.example.com", @app.reload.routed_domain
    end

    box = Box.new(old.dup)
    box.inspect_answer = { success: false, output: "", stderr: "Error: No such object: #{CONTAINER}" }
    assert_equal :waiting, route(box).status
    assert_empty box.routes
  end

  test "an old route that cannot be taken away is remembered, and so is the new one" do
    @app.update_columns(domain: "b.example.com", routed_domain: "a.example.com")
    box = Box.new("a.example.com" => [ "a-example-com", "#{CONTAINER}:3000" ])
    box.remove_fails = true
    assert_equal :failed, route(box).status
    assert_equal %w[a.example.com b.example.com], box.routes.keys

    box.remove_fails = false
    @app.reload.update!(domain: "c.example.com")
    assert route(box).ok?
    assert_equal [ "c.example.com" ], box.routes.keys
    assert_equal "c.example.com", @app.reload.routed_domain
  end

  test "a deploy may take over an old route of the app, not another app's" do
    other = @org.apps.create!(name: "blog", server: @server, deploy_method: "docker", container_id: "abcdefabcdef")
    box = Box.new
    box.others = "#{other.resource_key} #{"d" * 64} app-9-r1-x\n"
    at = ->(target) { Edge::KamalProxyAdapter::Route.new(service: "x", hosts: [ "shop.example.com" ], targets: [ target ]) }
    may = ->(route) { DomainRoute.may_take?(@app.reload, route, ssh: box) }

    assert may.(nil)
    assert may.(at.("#{CONTAINER}:80"))
    assert may.(at.("15c72f2e2f9e:3000")), "a container from an earlier Kamal deploy"
    [ "dddddddddddd:80", "app-9-r1-x:80", "abcdefabcdef:80" ].each { |target| refute may.(at.(target)), target }

    @app.update_columns(domain: "shop.example.com")
    foreign = Box.new("shop.example.com" => [ "blog-web", "ffffffffffff:80" ])
    assert_equal :failed, route(foreign).status
    refute may.(at.("ffffffffffff:80")), "it was refused when the domain was saved"

    @app.reload.route_domain!
    assert_equal "pending", @app.reload.route_status
    refute may.(at.("ffffffffffff:80")), "it is only being asked for again"
    foreign.list_fails = true
    assert_equal :failed, route(foreign).status
    refute may.(at.("ffffffffffff:80")), "no answer takes nothing back"

    @app.reload.update!(domain: "shop.example.net")
    assert_equal [ "pending", nil ], @app.reload.values_at(:route_status, :route_detail)
    refute may.(at.("ffffffffffff:80")), "a domain that was just saved, and nobody has looked at it yet"
    assert may.(at.("#{CONTAINER}:80"))
    route(Box.new.tap { |empty| empty.running = false })
    assert_equal "waiting", @app.reload.route_status
    assert may.(at.("ffffffffffff:80")), "the refusal was about another domain"
  end

  test "a domain whose first check got no answer is not a deploy's for the taking" do
    @app.update!(domain: "shop.example.com")
    box = Box.new("shop.example.com" => [ "blog-web", "ffffffffffff:80" ])
    box.list_fails = true
    assert_equal :failed, route(box).status
    assert_nil DomainRoute.refusal(@app), "nobody has said that it is taken"

    at = ->(target) { Edge::KamalProxyAdapter::Route.new(service: "x", hosts: [ "shop.example.com" ], targets: [ target ]) }
    may = ->(route) { DomainRoute.may_take?(@app.reload, route, ssh: box) }
    refute may.(at.("ffffffffffff:80")), "another site is served there"
    assert may.(nil), "nothing has it"
    assert may.(at.("#{CONTAINER}:80")), "it is the app's own"
    box = Box.new("shop.example.com" => [ "x", "eeeeeeeeeeee:80" ])
    assert may.(at.("eeeeeeeeeeee:80")), "that container is gone, so it serves nobody"

    # A deploy still running after an hour: the route job never came to look.
    @app.record_route(status: "failed", detail: "A deploy was still running after an hour.")
    refute may.(at.("ffffffffffff:80"))
  end

  test "a refusal ends with the route, also when an older route cannot be taken away" do
    @app.update_columns(domain: "new.example.com", routed_domain: "old.example.com", route_status: "failed",
                        route_detail: "new.example.com #{Edge::KamalProxyAdapter::TAKEN}, so it was left as it is.")
    box = Box.new("old.example.com" => [ "old-example-com", "#{CONTAINER}:3000" ])
    box.remove_fails = true
    assert_equal :failed, route(box).status
    assert_includes box.routes.keys, "new.example.com"
    assert_nil DomainRoute.refusal(@app)
  end

  test "a deploy goes first" do
    @app.update!(domain: "shop.example.com")
    @app.deployments.create!(status: "building")
    box = Box.new
    assert route(box).busy?
    assert_empty box.commands
  end

  test "a domain changed while its route was being made leaves no stray route" do
    @app.update!(domain: "first.example.com")
    box = Box.new
    box.on_deploy = -> { App.find(@app.id).update_columns(domain: "second.example.com") }
    assert route(box).busy?
    assert_empty box.routes
    box.on_deploy = nil
    assert route(box).ok?
    assert_equal [ "second.example.com" ], box.routes.keys
  end

  test "a deploy that starts while the container is looked at is left to it" do
    @app.update_columns(routed_domain: "old.example.com", domain: "shop.example.com")
    routes = { "old.example.com" => [ "old-example-com", "#{CONTAINER}:3000" ] }
    box = Box.new(routes.dup)
    box.running = false
    box.on_inspect = -> { @app.deployments.create!(status: "building") }
    assert route(box).busy?
    assert_equal routes, box.routes
    assert_equal "old.example.com", @app.reload.routed_domain
  end

  test "a route change that another process is making goes first" do
    @app.update!(domain: "shop.example.com")
    box = Box.new
    EdgeLock.stub(:hold, ->(*, **) { raise EdgeLock::Busy }) { assert route(box).busy? }
    assert_empty box.commands
  end

  test "two hostnames that give the same key both keep their route" do
    others = { "a-b.example.com" => [ "a-b-example-com", "ffffffffffff:80" ], "example.com" => [ "example-com", "ffffffffffff:80" ] }
    [ "a.b.example.com", "*.example.com" ].each do |domain|
      @app.update_columns(domain: domain, routed_domain: nil)
      box = Box.new(others.dup)
      assert route(box).ok?
      assert_equal others, box.routes.except(domain)
      assert_equal "#{CONTAINER}:3000", box.routes[domain].last
      service = box.routes[domain].first
      route(box)
      assert_equal service, box.routes[domain].first
    end
  end

  # What decides is the listing the change is made from.
  test "a hostname that another service takes at the last moment is not taken over" do
    @app.update!(domain: "shop.example.com")
    foreign = [ "blog-web", "ffffffffffff:80" ]
    box = Box.new
    box.on_list = -> { box.routes["shop.example.com"] = foreign }
    assert_equal :failed, route(box).status
    assert_equal foreign, box.routes["shop.example.com"]
    assert_equal 1, box.commands.grep(/proxy ls/).size
  end

  test "a container whose name only starts like one of the app's is somebody else's" do
    @app.update!(domain: "shop.example.com")
    [ "app-1-r1-ab", "app-1-r1-abc-2", CONTAINER.first(11) ].each do |name|
      foreign = { "shop.example.com" => [ "shop-example-com", "#{name}:80" ] }
      box = Box.new(foreign.dup)
      assert_equal :failed, route(box).status, name
      assert_equal foreign, box.routes
    end
    own = Box.new("shop.example.com" => [ "shop-example-com", "app-1-r1-abc:80" ])
    assert route(own).ok?
  end

  test "a path the proxy gets no 200 from is tried once more with the proxy's own" do
    @app.update!(domain: "shop.example.com")
    box = Box.new
    box.refuse_path = "/healthz"
    assert route(box).ok?
    assert_equal 2, box.commands.grep(/proxy deploy/).size
    assert_no_match(/health-check-path/, box.commands.grep(/proxy deploy/).last)
  end

  test "hostnames that would share a service name get their own, also when neither sees the other" do
    names = [ "a.b.example.com", "a-b.example.com", "a.b-example.com", "*.a.b.example.com" ].map do |domain|
      @app.update_columns(domain: domain, routed_domain: nil)
      box = Box.new
      assert route(box).ok?
      box.routes.values.sole.first
    end
    assert_equal names.uniq, names
    assert_equal names.drop(1), names.grep(/--\h{8}\z/), "with two dashes, which no plain name has"

    foreign = { "other.example.com" => [ names[1], "ffffffffffff:80" ], "service.target" => [ "service-target", "ffffffffffff:80" ] }
    @app.update_columns(domain: "a-b.example.com", routed_domain: nil)
    box = Box.new(foreign.dup)
    assert_equal :failed, route(box).status
    assert_equal foreign, box.routes
  end

  test "a service whose name reads like the listing's header is a route" do
    foreign = { "shop.example.com" => [ "service-target-host", "ffffffffffff:80" ] }
    @app.update_columns(domain: "shop.example.com")
    box = Box.new(foreign.dup)
    assert_equal :failed, route(box).status
    assert_equal foreign, box.routes
  end

  test "a domain stored with capitals comes back without them and keeps its route" do
    App.where(id: @app.id).update_all([ "domain = ?, routed_domain = 'Shop.Example.com'", "Shop.Example.com" ])
    box = Box.new
    assert route(box).ok?
    assert_equal [ "live", [ "shop.example.com" ] ], [ App.find(@app.id).route_status, box.routes.keys ]

    App.find(@app.id).update!(domain: "Shop.Example.com", notes: "changed")
    assert_equal "shop.example.com", App.find(@app.id).domain
    assert route(box).ok?
    assert_equal [ "shop.example.com" ], box.routes.keys
  end

  test "an answer about one domain does not land on another that was saved meanwhile" do
    @app.update!(domain: "a.example.com")
    box = Box.new
    route(box, dns: ->(_) { App.find(@app.id).update!(domain: "b.example.com"); nil })
    assert_equal [ "b.example.com", "pending", [ "a.example.com" ] ], App.find(@app.id).then { |a| [ a.domain, a.route_status, a.routed_domains ] }
    assert route(box).ok?
    assert_equal [ "b.example.com" ], box.routes.keys
  end

  test "a refusal is written down before the lock is given back, and a deploy that waited sees it" do
    waiting = App.find(@app.id)
    @app.update!(domain: "shop.example.com")
    box = Box.new("shop.example.com" => [ "blog-web", "ffffffffffff:80" ])
    seen = nil
    held = ->(*, **, &work) { work.call.tap { seen = App.find(@app.id).route_status } }
    EdgeLock.stub(:hold, held) { route(box) }
    assert_equal "failed", seen
    at = Edge::KamalProxyAdapter::Route.new(service: "x", hosts: [ "shop.example.com" ], targets: [ "ffffffffffff:80" ])
    refute DomainRoute.may_take?(waiting, at, ssh: box)
  end

  test "a DNS hint never lands on a newer answer" do
    @app.update_columns(domain: "shop.example.com", route_status: "live")
    late = ->(_) { App.find(@app.id).update_columns(route_status: "failed", route_detail: "taken"); "shop.example.com has no DNS record yet." }
    DomainRoute.note_missing_dns(@app, dns: late)
    assert_equal %w[failed taken], App.find(@app.id).values_at(:route_status, :route_detail)
  end

  test "what cannot be written down after a deploy does not reach the deploy" do
    @app.update_columns(domain: "shop.example.com")
    @app.stub(:record_route, ->(**) { raise "cable is down" }) { assert_nothing_raised { DomainRoute.deployed!(@app) } }
  end

  test "a domain from before the rules does not stop a form that sends it back" do
    { "Shop.Example.com:443" => "Shop.Example.com:443", "a.com, B.com" => "a.com, B.com" }.each do |old, sent|
      App.where(id: @app.id).update_all([ "domain = ?", old ])
      app = App.find(@app.id)
      assert app.update(domain: sent, notes: "changed"), app.errors.full_messages.to_sentence
    end
    refute App.find(@app.id).update(domain: "other one.com")
  end

  test "the job looks again while a deploy runs, and gives up in the end" do
    @app.update_columns(domain: "shop.example.com", route_status: "live")
    @app.deployments.create!(status: "building")
    DomainRouteJob.perform_now(@app.id, DomainRouteJob::MAX_TRIES)
    assert_equal "live", @app.reload.route_status, "a deploy routed it meanwhile"

    @app.update_columns(route_status: "pending")
    assert_enqueued_with(job: DomainRouteJob, args: [ @app.id, 1, { domain: "shop.example.com" } ]) { DomainRouteJob.perform_now(@app.id) }
    last = ->(domain) { assert_no_enqueued_jobs(only: DomainRouteJob) { DomainRouteJob.perform_now(@app.id, DomainRouteJob::MAX_TRIES, domain: domain) } }
    last.("older.example.com")
    assert_equal "pending", @app.reload.route_status, "the hour of a domain saved since has not passed"
    last.("shop.example.com")
    assert_equal "failed", @app.reload.route_status
  end

  test "a deploy records the route it made, and leaves an older one to be taken away" do
    @app.update_columns(domain: "shop.example.com")
    DomainRoute.deployed!(@app)
    assert_equal %w[live shop.example.com], @app.reload.values_at(:route_status, :routed_domain)

    @app.update_columns(domain: "new.example.com")
    assert_enqueued_with(job: DomainRouteJob) { DomainRoute.deployed!(@app) }
  end

  test "after a deploy, a domain that does not exist is mentioned and one behind a proxy is not" do
    @app.update_columns(domain: "shop.example.com")
    assert_enqueued_with(job: DomainRouteJob, args: [ @app.id, { dns_only: true } ]) { DomainRoute.deployed!(@app) }

    DomainRoute.note_missing_dns(@app, dns: ->(_) { "shop.example.com points to 198.51.100.4, not to this server (192.0.2.9)." })
    assert_nil @app.reload.route_detail
    DomainRoute.note_missing_dns(@app, dns: ->(_) { "shop.example.com has no DNS record yet. Add an A record that points to 192.0.2.9." })
    assert_match(/no DNS record yet/, @app.reload.route_detail)
    assert_equal "live", @app.route_status
  end

  test "the DNS hint says what to change" do
    @app.domain = "shop.example.com"
    dns = Struct.new(:found) { def getaddresses(_) = found }
    assert_nil DomainRoute.dns_hint(@app, resolver: dns.new([ "192.0.2.9" ]))
    assert_match(/no DNS record yet.*192\.0\.2\.9/, DomainRoute.dns_hint(@app, resolver: dns.new([])))
    assert_match(/points to 198\.51\.100\.4, not to this server/, DomainRoute.dns_hint(@app, resolver: dns.new([ "198.51.100.4" ])))
  end

  test "a pasted address becomes a hostname, and anything else is refused" do
    { "https://Shop.Example.com/path?x=1" => "shop.example.com", " shop.example.com. " => "shop.example.com", "" => nil, "*.example.com" => "*.example.com" }.each do |given, stored|
      @app.domain = given
      assert @app.valid?, given
      stored.nil? ? assert_nil(@app.domain) : assert_equal(stored, @app.domain)
    end
    [ "two words.com", "a,b.com", "-x.com", "$(id).com" ].each do |bad|
      @app.domain = bad
      refute @app.valid?, bad
    end
  end

  test "two apps on a server cannot have the same domain" do
    @app.update!(domain: "shop.example.com")
    other = @org.apps.new(name: "other", server: @server, domain: "Shop.example.com")
    refute other.valid?
    assert_match(/already used by shop/, other.errors[:domain].sole)

    # Nor by the way round: the domain first, on no server, and the server afterwards.
    other.server = nil
    assert_predicate other, :valid?
    other.save!
    refute AppFormChange.update(other, { server_id: @server.id })
    assert_match(/already used by shop/, other.errors[:domain].sole)
    assert_nil other.reload.server_id
  end

  test "a domain in capitals from before the rules is taken too, and another organization's app is not named" do
    App.where(id: @app.id).update_all(domain: "Shop.Example.com")
    other = Organization.create!(name: "Other").apps.new(name: "other", domain: "shop.example.com")
    assert_equal "is already used by another app on this server", other.domain_taken_on(@server.id)
  end
end
