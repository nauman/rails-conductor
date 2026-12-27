require "test_helper"
require_relative "../support/fake_caddy_host"

class EdgeMoveTest < ActiveSupport::TestCase
  setup do
    @org = Organization.create!(name: "Acme")
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.1", ssh_user: "deploy", edge_type: "caddy")
    @app = @org.apps.create!(name: "Shop", slug: "shop", server: @server, deploy_method: "docker", port: 3000,
                             domain: "shop.example.com", repository_url: "https://github.com/x/y.git")
    @first, @second = @app.candidate_ports.map { |port| "127.0.0.1:#{port}" }
  end

  # What `docker ps` says the app's own containers publish; nil when it cannot be asked.
  Docker = Struct.new(:ports) do
    def execute_with_status(_) = { success: !ports.nil?, output: ports.to_a.map { |at| "#{at}->3000/tcp, 9000/tcp\n" }.join }
  end

  def move(host, to: @second, running: [ @first, @second ])
    @server.stub(:ssh_configured?, true) do
      client = CaddyClient.new(@server, ssh_connection: host)
      EdgeMove.new(@app, ssh: Docker.new(running), edge: Edge::CaddyAdapter.new(@server, client: client)).to(to)
    end
  end

  test "hostnames that already left the fixed port are found and moved, all in one change" do
    host = FakeCaddyHost.new("shop.example.com" => @first, "www.shop.example.com" => @first,
                             "*.shop.example.com" => "127.0.0.1:3000", "blog.example.com" => "127.0.0.1:4000")
    move(host)

    assert_equal({ "shop.example.com" => @second, "www.shop.example.com" => @second,
                   "*.shop.example.com" => @second, "blog.example.com" => "127.0.0.1:4000" }, host.upstreams)
    assert_equal 1, host.loads
  end

  test "another app's own domain is not taken, whichever port it is on" do
    @org.apps.create!(name: "Blog", slug: "blog", server: @server, deploy_method: "docker", port: 4000,
                      domain: "blog.example.com", repository_url: "https://github.com/x/z.git")
    host = FakeCaddyHost.new("shop.example.com" => @first, "blog.example.com" => "127.0.0.1:3000")
    move(host)
    assert_equal "127.0.0.1:3000", host.upstreams["blog.example.com"]
  end

  test "a refused change moves nothing and is the edge's own error" do
    before = { "shop.example.com" => @first, "www.shop.example.com" => @first }
    host = FakeCaddyHost.new(before)
    host.on_load = :refuse
    assert_raises(CaddyClient::Error) { move(host) }
    assert_equal before, host.upstreams
  end

  test "a change that was made, but whose answer was lost, counts as made" do
    host = FakeCaddyHost.new("shop.example.com" => @first, "www.shop.example.com" => @first)
    host.on_load = :lose_reply
    assert_equal %w[shop.example.com www.shop.example.com], move(host)
  end

  test "when nobody can say where traffic goes, that is what is said" do
    host = FakeCaddyHost.new("shop.example.com" => @first)
    host.on_load = :go_dark
    assert_raises(EdgeMove::Unclear) { move(host) }
  end

  test "an empty answer is not an edge without routes" do
    host = FakeCaddyHost.new("shop.example.com" => @first)
    host.on_load = :go_blank
    assert_raises(EdgeMove::Unclear) { move(host) }

    # Loading what comes after an empty answer would wipe every site on the server.
    loads = host.loads
    assert_raises(EdgeMove::Unclear) { move(host) }
    assert_equal loads, host.loads
  end

  test "a refused change is not called done because the app's own domain was there already" do
    { "shop.example.com" => "www.shop.example.com", "www.shop.example.com" => "shop.example.com" }.each do |there, behind|
      host = FakeCaddyHost.new(there => @second, behind => @first)
      host.on_load = :refuse
      error = assert_raises(EdgeMove::Unclear) { move(host) }
      assert_includes error.message, "#{behind} is not"
    end
  end

  test "an address is known however Caddy was told it" do
    port = @first[/\d+\z/]
    [ "tcp/127.0.0.1:#{port}", "tcp4/127.0.0.1:#{port}", "tcp/localhost:#{port}", ":#{port}", "[::1]:#{port}" ].each do |written|
      host = FakeCaddyHost.new("shop.example.com" => @first, "www.shop.example.com" => written)
      move(host)
      assert_equal @second, host.upstreams["www.shop.example.com"], written
    end
  end

  test "somebody's own site on a port the app only might use is left alone" do
    ninth = "127.0.0.1:#{@app.candidate_ports.last}"
    host = FakeCaddyHost.new("shop.example.com" => @first)
    add(host, by_hand([ "manual.example.net" ], ninth))
    assert_equal [ "shop.example.com" ], move(host)
    assert_equal [ [ [ "shop.example.com" ], @second ], [ [ "manual.example.net" ], ninth ] ], table(host)

    # Somebody can have asked Conductor for that route, and its look is an app's then.
    host = FakeCaddyHost.new("shop.example.com" => @first, "manual.example.net" => "tcp4/#{ninth}", "api.shop.example.com" => ninth)
    assert_equal [ "shop.example.com" ], move(host)
    assert_equal [ "tcp4/#{ninth}", ninth ], host.upstreams.values_at("manual.example.net", "api.shop.example.com")

    # The fixed port is the app's, also before its domain has a route.
    host = FakeCaddyHost.new
    add(host, by_hand([ "old-name.example.net" ], "localhost:3000"))
    assert_equal %w[old-name.example.net shop.example.com], move(host).sort
  end

  test "a name the app had before moves with the container it goes to" do
    host = FakeCaddyHost.new("old-name.example.net" => @first)
    assert_equal %w[old-name.example.net shop.example.com], move(host).sort

    # Its domain was taken away during the deploy: nothing is added, what it has moves.
    @app.update_columns(domain: nil)
    host = FakeCaddyHost.new("old-name.example.net" => @first, "blog.example.com" => "127.0.0.1:4000")
    move(host)
    assert_equal({ "old-name.example.net" => @second, "blog.example.com" => "127.0.0.1:4000" }, host.upstreams)
  end

  test "nothing is moved while Docker does not say which ports are the app's" do
    host = FakeCaddyHost.new("shop.example.com" => @first)
    assert_raises(EdgeMove::Unclear) { move(host, running: nil) }
    assert_equal 0, host.loads
  end

  test "a hostname with a route on each of two http servers is moved when both are" do
    host = FakeCaddyHost.new("shop.example.com" => @second)
    host.config.dig("apps", "http", "servers")["internal"] =
      { "listen" => [ ":8443" ], "routes" => FakeCaddyHost.new("shop.example.com" => @first).config.dig("apps", "http", "servers", "srv0", "routes") }
    host.on_load = :refuse
    assert_raises(EdgeMove::Unclear) { move(host) }
    host.on_load = nil
    move(host)
    assert_equal 2, host.config.to_json.scan(@second).size
  end

  # As Caddy stores a site from a Caddyfile: the proxy is in a subroute.
  def by_hand(hosts, dial, more = {})
    { "match" => [ { "host" => hosts }.merge(more) ], "terminal" => true,
      "handle" => [ { "handler" => "subroute", "routes" => [ { "handle" => [ { "handler" => "encode" }, { "handler" => "reverse_proxy", "upstreams" => [ { "dial" => dial } ] } ] } ] } ] }
  end

  def add(host, *routes) = host.config.dig("apps", "http", "servers", "srv0", "routes").concat(routes)

  # [hosts, matcher path, address] of every route, in order.
  def table(host)
    host.config.dig("apps", "http", "servers", "srv0", "routes").map do |route|
      [ route.dig("match", 0, "host"), route.dig("match", 0, "path"), route.to_json[/"dial":"([^"]+)"/, 1] ].compact
    end
  end

  test "a route made by hand moves too, and keeps everything else about it" do
    host = FakeCaddyHost.new("shop.example.com" => @first)
    add(host, by_hand([ "shop.example.org", "www.example.org" ], "localhost:#{@first[/\d+\z/]}"),
        by_hand([ "shop.example.com" ], @first, "path" => [ "/ws/*" ]), by_hand([ "manual.example.com" ], "localhost:9000"))
    assert_equal %w[shop.example.com shop.example.org www.example.org], move(host).sort
    assert_equal [ [ [ "shop.example.com" ], @second ], [ [ "shop.example.org", "www.example.org" ], @second ],
                   [ [ "shop.example.com" ], [ "/ws/*" ], @second ], [ [ "manual.example.com" ], "localhost:9000" ] ], table(host)
    assert_equal 3, host.config.to_json.scan('"encode"').size
  end

  test "an app's own route made by hand becomes Conductor's, and its other hostnames move with it" do
    host = FakeCaddyHost.new
    add(host, by_hand([ "shop.example.com", "www.shop.example.com" ], "127.0.0.1:3000"))
    move(host)
    assert_equal [ [ [ "shop.example.com" ], @second ], [ [ "www.shop.example.com" ], @second ] ], table(host)
  end

  # Ids 4,000 apart have the same candidate ports.
  test "what is on another app's address stays, its aliases too" do
    @org.apps.create!(name: "Blog", slug: "blog", server: @server, deploy_method: "docker", port: 4000,
                      domain: "blog.example.com", repository_url: "https://github.com/x/z.git")
    third = "127.0.0.1:#{@app.candidate_ports[2]}"
    theirs = { "blog.example.com" => third, "www.blog.example.com" => third }
    host = FakeCaddyHost.new({ "shop.example.com" => @first, "www.shop.example.com" => @first }.merge(theirs))
    assert_equal %w[shop.example.com www.shop.example.com], move(host)
    assert_equal theirs, host.upstreams.slice(*theirs.keys)

    shared = FakeCaddyHost.new
    add(shared, by_hand([ "shop.example.com", "blog.example.com", "www.shop.example.com" ], @first))
    move(shared)
    assert_equal [ [ [ "shop.example.com" ], @second ], [ [ "www.shop.example.com" ], @second ], [ [ "blog.example.com" ], @first ] ], table(shared)
  end

  # Each load replaces the whole config.
  test "two apps on one server do not undo each other's change" do
    other = @org.apps.create!(name: "Blog", slug: "blog", server: @server, deploy_method: "docker", port: 4000,
                              domain: "blog.example.com", repository_url: "https://github.com/x/z.git")
    host = FakeCaddyHost.new("shop.example.com" => @first, "blog.example.com" => "127.0.0.1:4000")
    held = []
    EdgeLock.stub(:hold_server, ->(server, wait:, &work) { held << [ server, host.commands.size ]; work.call.tap { held << host.commands.size } }) do
      move(host)
      @server.stub(:ssh_configured?, true) do
        client = CaddyClient.new(@server, ssh_connection: host)
        client.upsert_route(domain: "new.example.com", upstream: "127.0.0.1:5000")
        client.remove_route("new.example.com")
        client.enable_on_demand_tls(subject: "*.example.com", ask_url: "http://127.0.0.1:9080/ask")
      end
    end
    assert_equal [ [ @server, 0 ], 2, [ @server, 2 ], 4, [ @server, 4 ], 6, [ @server, 6 ], 8 ], held, "every read and its load are inside the lock"
    assert other
  end

  test "a server whose routes somebody else is changing is left as it is" do
    host = FakeCaddyHost.new("shop.example.com" => @first)
    EdgeLock.stub(:hold_server, ->(*, **) { raise EdgeLock::Busy, "another change to the routes of box is still running" }) do
      error = assert_raises(CaddyClient::Error) { move(host) }
      assert_match(/still running/, error.message)
    end
    assert_equal 0, host.loads
  end

  test "an alias keeps the http server it is on" do
    host = FakeCaddyHost.new("shop.example.com" => @first)
    servers = host.config.dig("apps", "http", "servers")
    servers["internal"] = { "listen" => [ ":8443" ], "routes" => FakeCaddyHost.new("*.shop.example.com" => @first).config.dig("apps", "http", "servers", "srv0", "routes") }
    move(host)
    assert_equal 1, host.config.dig("apps", "http", "servers", "internal", "routes").size
    assert_equal 1, host.config.dig("apps", "http", "servers", "srv0", "routes").size
    assert_equal [ @second ], host.upstreams.values.uniq
  end

  test "on kamal-proxy a lost answer is settled by asking the proxy" do
    @server.update!(edge_type: "kamal_proxy")
    ssh = Object.new
    target = "aaaaaaaaaaaa:3000"
    ssh.define_singleton_method(:execute_with_status) do |command|
      if command.include?("kamal-proxy ls")
        { success: true, output: "Service Host Target State TLS\nshop shop.example.com #{target} running yes\n" }
      elsif command.include?("docker ps")
        { success: true, output: "" }
      else
        target = "bbbbbbbbbbbb:3000" if command.include?("bbbbbbbbbbbb")
        { success: false, output: "", stderr: "connection lost" }
      end
    end
    assert_equal [ "shop.example.com" ], EdgeMove.new(@app, ssh: ssh).to("bbbbbbbbbbbb:3000")
  end
end
