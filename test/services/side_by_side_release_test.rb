require "test_helper"
require "socket"

class SideBySideReleaseTest < ActiveSupport::TestCase
  include ShellBehaviour

  setup do
    user = User.create!(email: "sbs@example.com")
    @org = Organization.create_for(user, name: "Acme")
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "10.0.0.9", ssh_key: key, ssh_user: "deploy", edge_type: "caddy")
    @app = @org.apps.create!(name: "Appone", slug: "appone", server: @server, deploy_method: "kamal", port: 9080,
                             repository_url: "https://github.com/acme/appone.git", domain: "appone.example.com",
                             migrates: false, start_before_stop: true)
    @box = FakeCaddyBox.new("appone.example.com" => "127.0.0.1:9080", "tool.example.net" => "127.0.0.1:9080", "other.example.org" => "127.0.0.1:9030")
    @box.run("appone-web-old", 9080)
    @said = []
  end

  def release = @release ||= SideBySideRelease.new(@app, ssh: @box, log: ->(line) { @said << line }, pause: 0.01, patience: 1)

  # What `kamal deploy` does to the web role: starts the new container, waits until its
  # health check passes, and only then stops the old one.
  def kamal(patience: 3, as: "appone")
    old = @box.containers.select { |c| c.running && [ as, "appone" ].include?(c.service) }
    fresh = @box.run("#{as}-web-new", release.port, service: as)
    deadline = Time.now + patience
    sleep 0.01 until fresh.open || Time.now > deadline
    unless fresh.open
      fresh.running = false
      return false
    end
    @box.events << :old_stopped
    old.each { |c| c.running = false }
    true
  end

  test "visitors move to the new release before the old one stops" do
    release.prepare!
    assert release.around { kamal }, @said.join("\n")

    assert_equal %i[watched moved opened old_stopped], @box.events
    assert_equal({ "appone.example.com" => release.port, "tool.example.net" => release.port, "other.example.org" => 9030 }, @box.visitors_on)
    assert_equal [ release.port ], @box.containers.select(&:running).map(&:port)
    assert_equal release.port, @app.reload.port
  end

  test "each release takes a port that nothing uses, and never the one that serves" do
    @box.run("stranger", @app.candidate_ports.first, service: "stranger")
    release.prepare!

    assert_includes @app.candidate_ports.drop(1), release.port
  end

  test "a release that never answers leaves visitors and the old one alone" do
    release.prepare!
    @box.broken_ports << release.port

    refute release.around { kamal(patience: 1.5) }

    assert_empty @box.events
    assert_equal 9080, @box.visitors_on["appone.example.com"]
    assert_equal [ 9080 ], @box.containers.select(&:running).map(&:port)
    assert_equal 9080, @app.reload.port
    assert_match(/did not answer/, release.error)
  end

  test "a release that visitors cannot reach through Caddy is moved back" do
    release.prepare!
    @box.edge_broken_for = release.port

    refute release.around { kamal(patience: 1.5) }

    assert_match(/did not reach it through Caddy/, release.error)
    assert_equal %i[watched moved moved], @box.events
    assert_equal 9080, @box.visitors_on["appone.example.com"]
    assert_equal 9080, @box.visitors_on["tool.example.net"]
    assert_equal [ 9080 ], @box.containers.select(&:running).map(&:port)
    assert_equal 9080, @app.reload.port
  end

  test "a release that cannot be told to go on is not given any visitors" do
    release.prepare!
    @box.gate_refuses = true

    refute release.around { kamal(patience: 1.5) }

    assert_match(/no command can be run/, release.error)
    assert_empty @box.events
    assert_equal [ 9080 ], @box.containers.select(&:running).map(&:port)
  end

  test "an answer from Caddy that got lost is asked about again" do
    release.prepare!
    @box.caddy.on_load = :lose_reply

    assert release.around { kamal }, @said.join("\n")
    assert_equal release.port, @box.visitors_on["appone.example.com"]
  end

  test "a Caddy that refuses the change leaves visitors where they were" do
    release.prepare!
    @box.caddy.on_load = :refuse

    refute release.around { kamal(patience: 1.5) }
    assert_equal [ 9080 ], @box.containers.select(&:running).map(&:port)
    assert_equal 9080, @app.reload.port
  end

  # Another role can fail after the web role is done. The old web container is gone then.
  test "a deploy that fails after the old release stopped keeps visitors on the new one" do
    release.prepare!
    refute release.around { kamal && false }

    assert_equal release.port, @box.visitors_on["appone.example.com"]
    assert_equal [ release.port ], @box.containers.select(&:running).map(&:port)
    assert_equal release.port, @app.reload.port
  end

  test "a deploy that is killed between the move and the stop goes back to the old release" do
    release.prepare!
    refute release.around { @box.run("appone-web-new", release.port); wait_until_opened; false }

    assert_equal 9080, @box.visitors_on["appone.example.com"]
    assert_equal [ 9080 ], @box.containers.select(&:running).map(&:port)
  end

  test "a deploy that raises still puts visitors where something answers" do
    release.prepare!
    assert_raises(IOError) do
      release.around { @box.run("appone-web-new", release.port); wait_until_opened; raise IOError }
    end

    assert_equal 9080, @box.visitors_on["appone.example.com"]
  end

  # Conductor can be stopped after it moved the visitors and before it wrote that down.
  test "the port that serves is taken from Caddy when the record is behind" do
    live = @app.candidate_ports.first
    @box = FakeCaddyBox.new("appone.example.com" => "127.0.0.1:#{live}")
    @box.run("appone-web-old", 9080)
    @box.run("appone-web-mid", live)
    release.prepare!

    assert_equal live, @app.reload.port
    refute_equal live, release.port
    assert release.around { kamal }, @said.join("\n")
    assert_equal [ release.port ], @box.containers.select(&:running).map(&:port)
  end

  test "a container of the app that Kamal did not start is stopped as well, and another app's is not" do
    @box.run("appone-web-byhand", @app.candidate_ports.last, service: "")
    @box.run("appone2-web-1", 9099, service: "appone2")
    release.prepare!
    assert release.around { kamal }, @said.join("\n")

    assert_equal [ 9099, release.port ].sort, @box.containers.select(&:running).map(&:port).sort
  end

  # App#kamal_service_candidates calls both of these a name of foo-bar's.
  test "another app whose name differs only by a hyphen is never stopped" do
    @app.update_columns(slug: "foo-bar")
    @box.run("foobar-web-1", @app.candidate_ports.last, service: "foobar")
    release.prepare!
    assert release.around { kamal(as: "foo-bar") }, @said.join("\n")

    assert @box.on(@app.candidate_ports.last), "foobar was stopped by foo-bar's deploy"
  end

  test "when Caddy will not take the visitors back, the release they are sent to runs again" do
    release.prepare!
    @box.edge_broken_for = release.port
    @box.on_move = -> { @box.caddy.on_load = :refuse }

    refute release.around { kamal(patience: 0.5) }

    assert @box.on(@box.visitors_on["appone.example.com"]), "visitors are sent to a container that has stopped"
    assert @box.on(9080), "the old release has to stay"
    assert_match(/could not be moved back/, @said.last)
  end

  test "a first release has nothing to go back to, and says when Caddy does not reach it" do
    @box = FakeCaddyBox.new({})
    @box.edge_broken_for = release.prepare!.port
    assert release.around { kamal }, @said.join("\n")

    assert_equal release.port, @box.visitors_on["appone.example.com"]
    assert(@said.any? { |line| line.include?("does not answer through Caddy") })
  end

  test "what a cut-off deploy left behind is stopped before Kamal has to choose" do
    left = @app.candidate_ports.first
    @box.run("appone-web-cut-off", left)
    @box.caddy.upstreams.each_key { |domain| @box.caddy.config.dig("apps", "http", "servers", "srv0", "routes").find { |r| r.dig("match", 0, "host", 0) == domain }["handle"][0]["upstreams"][0]["dial"] = "127.0.0.1:#{left}" }

    release.prepare!

    assert_equal [ left ], @box.containers.select(&:running).map(&:port), "the release with the visitors has to be the one that stays"
    assert_equal left, @app.reload.port
  end

  test "visitors are not sent back to a release that Kamal was already told to stop" do
    release.prepare!
    @box.edge_broken_for = release.port
    @box.on_move = -> { @box.on(release.port).open = true }

    assert release.around { kamal }, @said.join("\n")

    assert_equal release.port, @box.visitors_on["appone.example.com"]
    assert_equal [ release.port ], @box.containers.select(&:running).map(&:port)
  end

  # As Caddy stores a site from a Caddyfile: the proxy is in a subroute.
  test "a live release behind a nested route is found, and not taken for a leftover" do
    live = @app.candidate_ports.first
    @box.run("appone-web-live", live)
    @box.caddy.config.dig("apps", "http", "servers", "srv0", "routes").each do |route|
      route["handle"] = [ { "handler" => "subroute", "routes" => [ { "handle" => [ { "handler" => "reverse_proxy", "upstreams" => [ { "dial" => "localhost:#{live}" } ] } ] } ] } ]
    end

    release.prepare!

    assert @box.on(live), "the release with the visitors was stopped"
    assert_equal live, @app.reload.port
  end

  # The real script, with a curl that answers as Caddy and a docker that notes its work.
  test "the watch tells Kamal to go on only while Caddy sends visitors to the new release" do
    Dir.mktmpdir do |bin|
      notes = File.join(bin, "notes")
      { "curl" => "cat #{bin}/config", "docker" => "echo \"$@\" >> #{notes}", "setsid" => 'exec "$@"' }.each do |name, body|
        File.write(File.join(bin, name), "#!/bin/sh\n#{body}\n", perm: 0o755)
      end
      told = lambda do |upstream|
        File.write(File.join(bin, "config"), { handle: [ { upstreams: [ { dial: upstream } ] } ] }.to_json)
        FileUtils.rm_f(notes)
        script = SideBySideRelease.watch(container: "abc", port: 2001, admin_port: 2019, seconds: 0)
        assert system({ "PATH" => "#{bin}:#{ENV["PATH"]}" }, "/bin/sh", "-c", "#{script} wait")
        File.exist?(notes)
      end

      assert told.call("127.0.0.1:2001")
      refute told.call("127.0.0.1:2000"), "the visitors are on the old release"
      refute told.call("127.0.0.1:20010"), "another port that begins the same"
    end
  end

  test "refuses while the app is in maintenance, or its domain goes somewhere else" do
    @app.update!(maintenance_mode: true)
    assert_raises(SideBySideRelease::Refused) { release.prepare! }

    @app.update!(maintenance_mode: false)
    @box = FakeCaddyBox.new("appone.example.com" => "10.0.0.5:80")
    @release = nil
    assert_raises(SideBySideRelease::Refused) { release.prepare! }
  end

  test "an unreadable Caddy refuses before anything starts" do
    @box.caddy.readable = false
    assert_raises(SideBySideRelease::Refused) { release.prepare! }
  end

  # The warm-up is shell that runs on the server, so it runs here, against a real port.
  test "the warm-up passes a quick app, waits out a slow start, and fails a broken one" do
    assert_equal 0, warm(->(_n) { [ 200, 0 ] })
    seen = 0
    assert_equal 0, warm(->(n) { seen = n; [ 200, n < 3 ? 1.2 : 0 ] }, quick: 1)
    assert_operator seen, :>=, 6, "a slow round must not count"
    refute_equal 0, warm(->(_n) { [ 500, 0 ] })
  end

  test "the warm-up lets a page that needs a sign-in pass, and fails when nothing listens" do
    assert_equal 0, warm(->(_n, path) { [ path == "/up" ? 200 : 401, 0 ] })
    _, _, status = run_shell(SideBySideRelease.warm_up(port: free_port, path: "/up", domain: "a.example.com", seconds: 3))
    refute_equal 0, status
  end

  private

  def wait_until_opened
    Timeout.timeout(5) { sleep 0.01 until @box.events.include?(:opened) }
  end

  def free_port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }

  def warm(reply, quick: 2)
    server = TCPServer.new("127.0.0.1", 0)
    count = 0
    thread = Thread.new do
      loop do
        client = server.accept
        path = client.gets.to_s.split[1]
        nil until client.gets.to_s.strip.empty?
        count += 1
        code, delay = reply.arity.abs == 2 ? reply.call(count, path) : reply.call(count)
        sleep delay
        client.write("HTTP/1.1 #{code} X\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        client.close
      end
    end
    _, _, status = run_shell(SideBySideRelease.warm_up(port: server.addr[1], path: "/up", domain: "a.example.com", seconds: 15, quick:))
    status
  ensure
    thread&.kill
    server&.close
  end
end
