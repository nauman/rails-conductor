require "test_helper"

class EdgeDetectorTest < ActiveSupport::TestCase
  test "host Caddy edge is detected and an inert kamal-proxy is flagged" do
    out = <<~OUT
      KAMAL_PROXY:basecamp/kamal-proxy:v0.9.2
      KAMAL_PROXY_STATE:created
      CADDY:yes
      CADDY_ADMIN:200
      PORT80:1
      PORT443:1
    OUT
    r = EdgeDetector.classify(out)
    assert_equal "caddy", r[:edge_type]
    assert_match(/Admin API/, r[:edge_detail])
    assert_match(/inert kamal-proxy/, r[:edge_detail], "should warn about the exact platepose trap")
  end

  test "a running kamal-proxy with no Caddy is kamal_proxy" do
    out = <<~OUT
      KAMAL_PROXY:basecamp/kamal-proxy:v0.9.2
      KAMAL_PROXY_STATE:running
      CADDY:no
      CADDY_ADMIN:000
      PORT80:1
      PORT443:1
    OUT
    r = EdgeDetector.classify(out)
    assert_equal "kamal_proxy", r[:edge_type]
    assert_match(/kamal-proxy/, r[:edge_detail])
  end

  test "caddy wins even when the admin API isn't reachable" do
    out = "KAMAL_PROXY:\nKAMAL_PROXY_STATE:none\nCADDY:yes\nCADDY_ADMIN:000\nPORT80:1\nPORT443:1\n"
    r = EdgeDetector.classify(out)
    assert_equal "caddy", r[:edge_type]
    refute_match(/Admin API/, r[:edge_detail])
    refute_match(/inert/, r[:edge_detail], "no kamal-proxy present, so no note")
  end

  test "something else on :80/:443 is 'other'" do
    out = "KAMAL_PROXY:\nKAMAL_PROXY_STATE:none\nCADDY:no\nCADDY_ADMIN:000\nPORT80:1\nPORT443:0\n"
    assert_equal "other", EdgeDetector.classify(out)[:edge_type]
  end

  test "nothing listening is 'none'" do
    out = "KAMAL_PROXY:\nKAMAL_PROXY_STATE:none\nCADDY:no\nCADDY_ADMIN:000\nPORT80:0\nPORT443:0\n"
    assert_equal "none", EdgeDetector.classify(out)[:edge_type]
  end

  test "blank output is 'unknown'" do
    assert_equal "unknown", EdgeDetector.classify("")[:edge_type]
  end

  # ---- what runs unasked ------------------------------------------------------

  CADDY = "KAMAL_PROXY:\nKAMAL_PROXY_STATE:none\nCADDY:yes\nCADDY_ON_HOST:yes\n" \
          "CADDY_LISTENS:1\nCADDY_ADMIN:200\nPORT80:1\nPORT443:1\n".freeze
  PROXY = "KAMAL_PROXY:basecamp/kamal-proxy\nKAMAL_PROXY_STATE:running\nKAMAL_PROXY_LISTENS:2\nCADDY:no\nCADDY_ADMIN:000\nPORT80:1\nPORT443:1\n".freeze
  NOTHING = "KAMAL_PROXY:\nKAMAL_PROXY_STATE:none\nCADDY:no\nCADDY_ADMIN:000\nPORT80:0\nPORT443:0\n".freeze

  FakeSsh = Struct.new(:answer) do
    def execute(*) = answer
    def success? = !answer.nil?
    def error = "Connection refused"
  end

  def filled_in(server, answer)
    SshConnection.stub(:new, FakeSsh.new(answer)) { EdgeDetector.new(server).fill_in! }
  end

  def server!(**attrs)
    org = Organization.create_for(User.create!(email: "edge@example.com"), name: "Edge")
    org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.7", ssh_user: "deploy",
                        ssh_key: org.ssh_keys.create!(name: "k", private_key: valid_private_key), **attrs)
  end

  test "an open question is answered, also one that was once answered with none" do
    [ nil, "none", "unknown" ].each do |edge|
      server = Server.find_by(name: "box") || server!
      server.update!(edge_type: edge, edge_checked_at: nil)
      assert filled_in(server, CADDY)
      assert_equal "caddy", server.reload.edge_type
      assert_in_delta Time.current, server.edge_checked_at, 5
    end
  end

  test "a settled answer is never overturned" do
    %w[kamal_proxy caddy].zip([ CADDY, PROXY ]) do |edge, looks_like|
      server = Server.find_by(name: "box") || server!
      server.update!(edge_type: edge)
      refute filled_in(server, looks_like)
      assert_equal edge, server.reload.edge_type
    end
  end

  test "a server where apps were deployed keeps its record, and what was seen is said" do
    server = server!(edge_type: "none")
    adopted = server.organization.apps.create!(name: "adopted", slug: "adopted", server: server, deploy_method: "docker")
    adopted.update_columns(container_status: "running")
    refute filled_in(server.reload, CADDY), "one that Conductor never deployed runs there too"
    adopted.update_columns(container_status: nil)
    tried = adopted.deployments.create!(user: User.first, status: "failed")
    refute filled_in(server.reload, CADDY), "a deploy that failed may have left its release running"
    tried.update_columns(status: "blocked")
    assert filled_in(server.reload, CADDY), "one that was blocked never ran"
    server.update!(edge_type: "none")
    adopted.destroy!

    app = server.organization.apps.create!(name: "live", slug: "live", server: server, deploy_method: "docker")
    app.deployments.create!(user: User.first, status: "succeeded", completed_at: 1.day.ago)

    SshConnection.stub(:new, FakeSsh.new(CADDY)) do
      detector = EdgeDetector.new(server.reload)
      refute detector.fill_in!
      assert_match(/Host Caddy/, detector.unrecorded)
      assert_equal "none", server.reload.edge_type
      assert detector.detect_and_update!, "a person who asks still gets it"
    end
    assert_equal "caddy", server.reload.edge_type
  end

  test "only a proven answer is written" do
    server = server!(edge_type: "other")
    { "its own process in a container" => CADDY.sub("ON_HOST:yes", "ON_HOST:"),
      "behind another web server" => CADDY.sub("LISTENS:1", "LISTENS:0"),
      "next to a running kamal-proxy" => CADDY.sub("STATE:none", "STATE:running"),
      "a kamal-proxy on other ports" => PROXY.sub("LISTENS:2", "LISTENS:0"),
      "nothing at all" => NOTHING }.each do |why, answer|
      refute filled_in(server, answer), why
      assert_equal "other", server.reload.edge_type, why
    end

    assert filled_in(server, PROXY)
    assert_equal "kamal_proxy", server.reload.edge_type
  end

  # The probe's own shell, over processes that the kernel says are in a container or not.
  test "the probe tells a Caddy on the host from one in a container" do
    on_host = ->(cgroups) do
      in_a_sandbox(files: cgroups.to_h { |pid, group| [ "proc/#{pid}/cgroup", "0::#{group}\n" ] }) do |dir|
        FileUtils.mkdir_p("#{dir}/bin")
        File.write("#{dir}/bin/pgrep", "#!/bin/sh\nprintf '%s\\n' #{cgroups.keys.join(" ")}\n#{"exit 1" if cgroups.empty?}\n")
        FileUtils.chmod(0o755, "#{dir}/bin/pgrep")
        line = EdgeDetector::DETECT_COMMAND.lines.grep(/CADDY_ON_HOST/).first.gsub("/proc/", "#{dir}/proc/")
        out, = run_shell(line, env: { "PATH" => "#{dir}/bin:/usr/bin:/bin" })
        break out.strip
      end
    end

    assert_equal "CADDY_ON_HOST:yes", on_host.({ 7 => "/system.slice/caddy.service" })
    assert_equal "CADDY_ON_HOST:", on_host.({ 7 => "/system.slice/docker-abc.scope" })
    assert_equal "CADDY_ON_HOST:yes", on_host.({ 7 => "/system.slice/docker-abc.scope", 8 => "/system.slice/caddy.service" })
    assert_equal "CADDY_ON_HOST:", on_host.({})

    gone = EdgeDetector::DETECT_COMMAND.lines.grep(/CADDY_ON_HOST/).first.gsub("/proc/", "/nonexistent/").sub("$(pgrep -x caddy 2>/dev/null)", "7")
    assert_equal "CADDY_ON_HOST:", run_shell(gone).first.strip, "a process that has just ended proves nothing"
  end

  test "the probe reads the ports from what Caddy and Docker really print" do
    listens = ->(key, tool, output) do
      in_a_sandbox(files: { tool => "#!/bin/sh\ncat <<'EOT'\n#{output}\nEOT\n" }) do |dir|
        FileUtils.chmod(0o755, "#{dir}/#{tool}")
        line = EdgeDetector::DETECT_COMMAND.lines.grep(/#{key}/).first
        break run_shell(line, env: { "PATH" => "#{dir}:/usr/bin:/bin" }).first.strip.split(":").last.to_i
      end
    end

    assert_equal 1, listens.("CADDY_LISTENS", "curl", '{"srv0":{"listen":[":443"],"routes":[]}}')
    assert_equal 1, listens.("CADDY_LISTENS", "curl", '{"srv0":{"listen":["[::]:8080","[::]:80"],"routes":[]}}')
    assert_equal 0, listens.("CADDY_LISTENS", "curl", '{"srv0":{"listen":[":8080"],"routes":[{"dial":"10.0.0.5:80"}]}}')
    assert_equal 0, listens.("CADDY_LISTENS", "curl", '{"srv0":{"listen":["127.0.0.1:443","[::1]:80"],"routes":[]}}'), "one that only the server itself reaches"
    assert_equal 1, listens.("CADDY_LISTENS", "curl", '{"srv0":{"listen":["127.0.0.1:9000","0.0.0.0:443"],"routes":[]}}')
    assert_equal 2, listens.("KAMAL_PROXY_LISTENS", "docker", "80/tcp -> 0.0.0.0:80\n80/tcp -> [::]:80\n443/tcp -> 0.0.0.0:443\n443/udp -> 0.0.0.0:443")
    assert_equal 0, listens.("KAMAL_PROXY_LISTENS", "docker", "80/tcp -> 127.0.0.1:8080\n443/tcp -> 127.0.0.1:443")
  end

  test "a server that cannot be reached, or says nothing, leaves the record alone" do
    server = server!(edge_type: "none")
    refute filled_in(server, nil)
    refute filled_in(server, "")
    assert_equal "none", server.reload.edge_type
    assert_nil server.edge_checked_at
  end
end
