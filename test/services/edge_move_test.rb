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

  def move(host, to: @second)
    @server.stub(:ssh_configured?, true) do
      client = CaddyClient.new(@server, ssh_connection: host)
      EdgeMove.new(@app, ssh: nil, edge: Edge::CaddyAdapter.new(@server, client: client)).to(to)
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
      else
        target = "bbbbbbbbbbbb:3000" if command.include?("bbbbbbbbbbbb")
        { success: false, output: "", stderr: "connection lost" }
      end
    end
    assert_equal [ "shop.example.com" ], EdgeMove.new(@app, ssh: ssh).to("bbbbbbbbbbbb:3000")
  end
end
