require "test_helper"

# The fixtures are `docker inspect` / `docker image inspect` / the state file of a
# kamal-proxy v0.9.0 started exactly as Kamal 2.10.1 boots it (named config
# volume, kamal network, 80/443, unless-stopped, max-size=10m), captured from a
# real Docker and renamed to production names.
class KamalProxyRunSpecTest < ActiveSupport::TestCase
  FIXTURES = Rails.root.join("test/fixtures/files/kamal_proxy")

  def container = JSON.parse(FIXTURES.join("container.json").read).first
  def image = JSON.parse(FIXTURES.join("image.json").read).first

  def spec(c = container) = KamalProxyRunSpec.new(c, image)

  test "rebuilds the Kamal-booted proxy with the same name, network, ports, volume, restart and logs" do
    s = spec
    assert s.reproducible?, s.unsupported.inspect
    assert_equal %w[
      docker create --name kamal-proxy --network kamal --restart unless-stopped
      --publish 443:443/tcp --publish 80:80/tcp
      --volume kamal-proxy-config:/home/kamal-proxy/.config/kamal-proxy
      --log-opt max-size=10m --ipc private --stop-timeout 1
      basecamp/kamal-proxy:v0.10.5 kamal-proxy run
    ], s.create_argv("basecamp/kamal-proxy:v0.10.5")
    assert_equal "basecamp/kamal-proxy", s.repository
    assert_equal "v0.9.0", s.tag
    assert_equal [ "127.0.0.1", "80" ], s.host_address_for(80)
  end

  test "extra networks are connected, with their aliases, before the container starts" do
    c = container
    c["NetworkSettings"]["Networks"]["private"] = { "Aliases" => [ "edge", c["Id"][0, 12] ] }
    assert_equal [ "docker network connect --alias edge private kamal-proxy" ], spec(c).connect_commands
  end

  test "a port bound to one address keeps that address, and probes go there" do
    c = container
    c["HostConfig"]["PortBindings"]["80/tcp"] = [ { "HostIp" => "10.0.0.5", "HostPort" => "80" } ]
    assert_includes spec(c).create_argv("x:y"), "10.0.0.5:80:80/tcp"
    assert_equal [ "10.0.0.5", "80" ], spec(c).host_address_for(80)
  end

  {
    "Privileged" => true,
    "CapAdd" => [ "NET_ADMIN" ],
    "ExtraHosts" => [ "a:1.2.3.4" ],
    "Dns" => [ "1.1.1.1" ],
    "Memory" => 1024,
    "Sysctls" => { "net.core.somaxconn" => "1024" },
    "ReadonlyRootfs" => true,
    "AutoRemove" => true
  }.each do |field, value|
    test "refuses a container started with #{field}" do
      c = container
      c["HostConfig"][field] = value
      s = spec(c)
      assert_not s.reproducible?
      assert s.unsupported.any? { |u| u.include?(field) }, s.unsupported.inspect
    end
  end

  test "refuses added environment and names it without printing the value" do
    c = container
    c["Config"]["Env"] += [ "ACME_TOKEN=hunter2" ]
    s = spec(c)
    assert_not s.reproducible?
    assert_equal [ "ACME_TOKEN" ], s.summary[:added_env_names]
    assert_no_match(/hunter2/, s.summary.to_json)
  end

  test "refuses a tmpfs mount, a shared network namespace and a stopped container" do
    c = container
    c["Mounts"] << { "Type" => "tmpfs", "Destination" => "/tmp" }
    c["HostConfig"]["NetworkMode"] = "container:abc"
    c["State"]["Running"] = false
    reasons = spec(c).unsupported.join(" | ")
    assert_match(/tmpfs/, reasons)
    assert_match(/container:abc/, reasons)
    assert_match(/not running/, reasons)
  end

  test "refuses a bind mount with shared propagation or SELinux relabelling" do
    c = container
    c["Mounts"] << { "Type" => "bind", "Source" => "/srv/x", "Destination" => "/x", "RW" => true, "Propagation" => "rshared", "Mode" => "" }
    c["Mounts"] << { "Type" => "bind", "Source" => "/srv/y", "Destination" => "/y", "RW" => true, "Propagation" => "rprivate", "Mode" => "z" }
    reasons = spec(c).unsupported.join(" | ")
    assert_match(/rshared/, reasons)
    assert_match(/mode z/, reasons)
  end

  test "the idle timeout replaces one already in the run command, in either spelling" do
    c = container
    c["Config"]["Cmd"] = %w[kamal-proxy run --idle-timeout=30s --debug]
    assert_equal %w[kamal-proxy run --debug --idle-timeout=905s], spec(c).cmd_with_idle_timeout(905)
    c["Config"]["Cmd"] = %w[kamal-proxy run --idle-timeout 30s]
    assert_equal %w[kamal-proxy run --idle-timeout=905s], spec(c).cmd_with_idle_timeout(905)
    assert_equal %w[kamal-proxy run --idle-timeout 30s], spec(c).cmd, "the old container's command is not changed"
  end

  test "a previous run's label is not carried into the next container" do
    c = container
    c["Config"]["Labels"]["io.conductor.proxy-update"] = "20261225000000-aaaaaa"
    argv = spec(c).create_argv("x:y", run_label: "20261226000000-bbbbbb")
    assert_equal [ "io.conductor.proxy-update=20261226000000-bbbbbb" ], argv.each_cons(2).select { |a, _| a == "--label" }.map(&:last)
  end

  test "secret-looking run flags are printed redacted" do
    c = container
    c["Config"]["Cmd"] = %w[kamal-proxy run --acme-key=abc --api-token xyz --http-port 80]
    assert_equal %w[kamal-proxy run --acme-key=[redacted] --api-token [redacted] --http-port 80], spec(c).summary[:run_command]
  end
end

class KamalProxyInspectionTest < ActiveSupport::TestCase
  FIXTURES = Rails.root.join("test/fixtures/files/kamal_proxy")

  def answer(state: FIXTURES.join("state.json").read)
    [
      KamalProxyInspection::MARK_CONTAINER, FIXTURES.join("container.json").read,
      KamalProxyInspection::MARK_IMAGE, FIXTURES.join("image.json").read,
      KamalProxyInspection::MARK_STATE, state
    ].join("\n")
  end

  test "reads every route and host from the proxy's state file" do
    r = KamalProxyInspection.parse(answer)
    assert r.ok?
    assert_equal %w[app1-web app2-web], r.routes.map(&:service)
    assert_equal %w[a.test www.a.test b.test], r.report[:hosts]
    assert_equal [ false, true ], r.routes.map(&:tls)
    assert r.state_readable
  end

  test "an unreadable state file is reported, and the update refuses on it" do
    r = KamalProxyInspection.parse(answer(state: KamalProxyInspection::NO_STATE))
    assert r.ok?
    assert_not r.state_readable
    assert_includes KamalProxyUpdate.new(nil, r, ssh: Object.new).refusals("v0.10.5").join, "routes could not be read"
  end

  # The command is what runs on the live server; run it against a fake docker
  # so a quoting slip shows up here and not there.
  test "the inspection command, run, prints the three sections and changes nothing" do
    in_a_sandbox do |dir|
      bin = File.join(dir, "bin")
      FileUtils.mkdir_p(bin)
      File.write(File.join(bin, "docker"), <<~SH)
        #!/bin/sh
        echo "$*" >> #{dir}/calls
        case "$1 $2" in
          "inspect -f") echo sha256:img ;;
          "inspect kamal-proxy") cat #{FIXTURES.join('container.json')} ;;
          "image inspect") cat #{FIXTURES.join('image.json')} ;;
          "exec kamal-proxy") cat #{FIXTURES.join('state.json')} ;;
          *) exit 1 ;;
        esac
      SH
      File.chmod(0o755, File.join(bin, "docker"))
      %w[cat].each { |t| File.symlink(`command -v #{t}`.strip, File.join(bin, t)) }

      out, _err, code = run_shell(KamalProxyInspection.command, env: { "PATH" => bin })
      assert_equal 0, code
      r = KamalProxyInspection.parse(out)
      assert r.ok?
      assert_equal 2, r.routes.size
      calls = File.read(File.join(dir, "calls"))
      assert_no_match(/^(stop|rm|run|create|pull|rename|start)/, calls)
    end
  end

  test "no kamal-proxy on the host is a clear failure" do
    in_a_sandbox do |dir|
      bin = File.join(dir, "bin")
      FileUtils.mkdir_p(bin)
      File.write(File.join(bin, "docker"), "#!/bin/sh\nexit 1\n")
      File.chmod(0o755, File.join(bin, "docker"))
      _out, err, code = run_shell(KamalProxyInspection.command, env: { "PATH" => bin })
      assert_equal 91, code
      assert_match(/no kamal-proxy container/, err)
    end
  end
end
