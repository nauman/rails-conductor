require "test_helper"

# "Prepare this server": from a bare box with root to one an app can be deployed
# to — packages, Docker, a deploy user in the docker group, hardening, the network
# and the proxy. The shell is run, not read (test/support/shell_behaviour.rb).
class PrepareServerTest < ActiveSupport::TestCase
  # Answers each script by the marker it prints; records who ran what.
  class FakeSsh
    attr_reader :ran

    def initialize(name, log, fail_on: nil)
      @name = name
      @log = log
      @fail_on = fail_on
    end

    def execute_with_status(cmd)
      marker = cmd[/^\s*echo ([A-Z_]+_OK)\s*$/, 1] || (cmd.include?("DEPLOY_SUDO_OK") ? "DEPLOY_SUDO_OK" : nil)
      @log << [ @name, marker || cmd.lines.first.to_s.strip[0, 60] ]
      ok = @fail_on.nil? || marker != @fail_on
      { success: ok, exit_code: ok ? 0 : 1, stdout: ok ? marker.to_s : "", stderr: ok ? "" : "boom", output: ok ? marker.to_s : "boom" }
    end
  end

  FakeAudit = Struct.new(:status) do
    def audit = Struct.new(:ok?, :status, :checks).new(true, status, [])
  end

  setup do
    user = User.create!(email: "prepare@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "192.0.2.10", ssh_key: @key, ssh_user: "root")
    @log = []
  end

  def prepare(root: FakeSsh.new(:root, @log), deploy: FakeSsh.new(:deploy, @log), **opts)
    PrepareServer.new(@server, root_ssh: root, deploy_ssh: deploy, auditor: FakeAudit.new(:secure),
                      after: -> { @log << [ :conductor, "refresh" ] }, **opts).call
  end

  test "goes from root to a deploy user with Docker, the network and the proxy" do
    result = prepare

    assert result.ok?, result.error
    assert_equal "deploy", @server.reload.ssh_user
    assert_equal %w[check packages docker guard provision verify_deploy_sudo grant_sudo_wrappers firewall close_db ssh_harden
                    reached proxy],
                 result.steps.map { |s| s[:step] }
    assert_equal [ :deploy, "PROXY_OK" ], @log[-2], "the proxy is started by deploy, never by root"
    assert_equal [ :conductor, "refresh" ], @log.last
  end

  # Docker before hardening: the group deploy joins has to exist by then, and a
  # failed install leaves the way in exactly as it was.
  test "a failed step stops the run before the way in is touched" do
    %w[CHECK_OK PACKAGES_OK DOCKER_OK].each do |marker|
      @log.clear
      result = prepare(root: FakeSsh.new(:root, @log, fail_on: marker))

      refute result.ok?
      assert_match(/boom/, result.error)
      assert_equal marker, @log.last.last
      assert_equal "root", @server.reload.ssh_user
    end
  end

  test "a proxy that fails leaves a hardened server that can be prepared again" do
    refute prepare(deploy: FakeSsh.new(:deploy, @log, fail_on: "PROXY_OK")).ok?
    assert_equal "deploy", @server.reload.ssh_user
    assert prepare.ok?
  end

  test "the reason is what the step said, not the locale warning of a bare box" do
    ssh = Object.new
    ssh.define_singleton_method(:execute_with_status) do |_|
      { success: false, exit_code: 3, stdout: "", output: "", stderr: "bash: warning: setlocale: LC_ALL: cannot change locale\nport 80 is already used by nginx.\n" }
    end
    assert_equal "port 80 is already used by nginx.", prepare(root: ssh).error
  end

  # The way back is set before anything touches the way in, and taken away only by a
  # new login as deploy.
  test "a server deploy cannot reach after hardening is left to undo itself, and says so" do
    result = prepare(deploy: FakeSsh.new(:deploy, @log, fail_on: "REACHED_OK"))

    refute result.ok?
    assert_match(/undoes what this run changed.* within 10 minutes/, result.error)
    guard = @log.index([ :root, "GUARD_OK" ])
    assert guard < @log.index([ :root, "FIREWALL_OK" ])
    refute_includes @log, [ :deploy, "PROXY_OK" ]
  end

  test "each finished step is reported as it happens" do
    seen = []
    prepare(progress: ->(steps) { seen << steps.last[:step] })
    assert_equal "check", seen.first
    assert_equal "proxy", seen.last
  end

  test "no way in as root or as deploy with sudo says what to do about it" do
    result = PrepareServer.new(@server, deploy_ssh: FakeSsh.new(:deploy, @log)).call
    refute result.ok?
    assert_match(/add Conductor's key to root@192.0.2.10/, result.error)
  end

  # ---- the shell ------------------------------------------------------------

  # PACKAGES with its two host paths moved into the sandbox.
  def packages_in(dir)
    FileUtils.mkdir_p("#{dir}/jail.d")
    PrepareServer::PACKAGES.gsub(PrepareServer::AUTH_LOG, "#{dir}/auth.log").gsub(PrepareServer::FAIL2BAN_JAILS, "#{dir}/jail.d")
  end

  # A bin directory of stubs. Every call is appended to `calls`.
  def stubs(dir, **tools)
    bin = File.join(dir, "bin")
    FileUtils.mkdir_p(bin)
    { sudo: 'if [ "$1" = -n ]; then shift; fi; exec "$@"', id: "echo 0", sleep: "exit 0", timeout: 'shift; exec "$@"' }.merge(tools).each do |name, body|
      next if body.nil?

      File.write("#{bin}/#{name}", "#!/bin/sh\necho \"#{name} $*\" >> #{dir}/calls\n#{body}\n")
      File.chmod(0o755, "#{bin}/#{name}")
    end
    %w[cat mktemp rm mkdir grep printf awk sed head env touch chmod tr tee test].each do |real|
      path = [ "/bin/#{real}", "/usr/bin/#{real}" ].find { |p| File.executable?(p) } or next
      FileUtils.ln_sf(path, "#{bin}/#{real}") unless File.exist?("#{bin}/#{real}")
    end
    { "PATH" => bin, "HOME" => dir }
  end

  def calls(dir) = File.exist?("#{dir}/calls") ? File.read("#{dir}/calls") : ""

  # CHECK with its host paths moved into the sandbox. `listening` are ports in hex,
  # as /proc/net/tcp writes them.
  def check_in(dir, listening: [], proc_file: true)
    if proc_file
      rows = [ "  sl  local_address rem_address   st" ] + listening.map { |p| "   0: 00000000:#{p} 00000000:0000 0A 00000000" } +
             [ "   9: 0100007F:0050 0100007F:D431 01 00000000" ]
      File.write("#{dir}/tcp", rows.join("\n") + "\n")
    end
    PrepareServer::CHECK.gsub("/proc/net/tcp6", "#{dir}/tcp6").gsub(%r{/proc/net/tcp\b}, "#{dir}/tcp").gsub("/etc/postgresql", "#{dir}/postgresql")
  end

  test "the check passes on a bare apt box and changes nothing" do
    in_a_sandbox do |dir|
      out, err, status = run_shell(check_in(dir), env: stubs(dir, "apt-get": "exit 1"))
      assert_equal 0, status, err
      assert_includes out, "CHECK_OK"
      refute_match(/apt-get /, calls(dir))
    end
  end

  test "the check names what already holds a web port, and refuses without the name too" do
    in_a_sandbox do |dir|
      ss = %q{case "$*" in *:80*) echo 'LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:(("nginx",pid=7,fd=6))';; esac}
      out, err, status = run_shell(check_in(dir, listening: %w[0016 0050]), env: stubs(dir, "apt-get": "exit 1", ss: ss))
      refute_equal 0, status
      refute_includes out, "CHECK_OK"
      assert_match(/port 80 is already used by nginx/, err)

      FileUtils.rm("#{dir}/bin/ss")
      _, err, status = run_shell(check_in(dir, listening: %w[01BB]), env: { "PATH" => "#{dir}/bin" })
      refute_equal 0, status
      assert_match(/port 443 is already used by another program/, err)
    end
  end

  test "a check that could not look at the ports is a refusal, not a pass" do
    in_a_sandbox do |dir|
      out, err, status = run_shell(check_in(dir, proc_file: false), env: stubs(dir, "apt-get": "exit 1"))
      refute_equal 0, status
      refute_includes out, "CHECK_OK"
      assert_match(/could not see which ports are in use/, err)
    end
  end

  test "a running kamal-proxy that serves both web ports is the expected holder" do
    in_a_sandbox do |dir|
      both = %q{case "$1" in port) echo 0.0.0.0:1 ;; *) echo true ;; esac}
      _, err, status = run_shell(check_in(dir, listening: %w[0050 01BB]), env: stubs(dir, "apt-get": "exit 1", docker: both))
      assert_equal 0, status, err

      only80 = %q{case "$*" in "port kamal-proxy 80/tcp") echo 0.0.0.0:80 ;; port*) exit 1 ;; *) echo true ;; esac}
      _, err, status = run_shell(check_in(dir, listening: %w[0050]), env: stubs(dir, "apt-get": "exit 1", docker: only80))
      refute_equal 0, status
      assert_match(/kamal-proxy.*does not publish ports 80 and 443/, err)
    end
  end

  # HardenServer would rebind and restart it, which nobody agreed to here.
  test "a server whose Postgres is open to the outside is not a new server" do
    in_a_sandbox(files: { "postgresql/16/main/postgresql.conf" => "listen_addresses = '*'\n" }) do |dir|
      _, err, status = run_shell(check_in(dir, listening: %w[1538]), env: stubs(dir, "apt-get": "exit 1"))
      refute_equal 0, status
      assert_match(/Postgres/, err)
      assert_equal 0, run_shell(check_in(dir), env: { "PATH" => "#{dir}/bin" }).last, "a closed one is left alone by hardening"
    end
  end

  test "a box without apt is refused by name" do
    in_a_sandbox do |dir|
      _, err, status = run_shell(check_in(dir), env: stubs(dir))
      refute_equal 0, status
      assert_match(/Ubuntu or Debian/, err)
    end
  end

  # A fresh VPS is often still running its first-boot updates.
  test "packages wait out a locked apt, and give up with a reason" do
    in_a_sandbox do |dir|
      flaky = %(n=$(cat #{dir}/n 2>/dev/null || echo 0); echo $((n+1)) > #{dir}/n; [ "$n" -ge 2 ])
      out, err, status = run_shell(packages_in(dir), env: stubs(dir, "apt-get": flaky))
      assert_equal 0, status, err
      assert_includes out, "PACKAGES_OK"
      assert_match(/install .*sudo.*ufw/, calls(dir))
    end
    in_a_sandbox do |dir|
      out, err, status = run_shell(packages_in(dir), env: stubs(dir, "apt-get": "echo 'Could not get lock' >&2; exit 100"))
      refute_equal 0, status
      refute_includes out, "PACKAGES_OK"
      assert_match(/Could not get lock/, err)
    end
  end

  test "fail2ban reads the journal only on a box that keeps no SSH log file" do
    in_a_sandbox do |dir|
      assert_equal 0, run_shell(packages_in(dir), env: stubs(dir, "apt-get": "exit 0")).last
      assert_equal "[sshd]\nbackend = systemd\n", File.read("#{dir}/jail.d/00-conductor-sshd-backend.local")
    end
    in_a_sandbox(files: { "auth.log" => "" }) do |dir|
      assert_equal 0, run_shell(packages_in(dir), env: stubs(dir, "apt-get": "exit 0")).last
      assert_empty Dir["#{dir}/jail.d/*"]
    end
  end

  test "Docker is left alone when it already works" do
    in_a_sandbox do |dir|
      out, err, status = run_shell(PrepareServer::DOCKER, env: stubs(dir, docker: "exit 0", curl: "exit 1", getent: "exit 0", systemctl: "exit 0"))
      assert_equal 0, status, err
      assert_includes out, "DOCKER_OK"
      refute_match(/^curl/, calls(dir))
    end
  end

  # The client without its engine is what an interrupted install leaves behind.
  test "a half-finished Docker install is finished" do
    in_a_sandbox do |dir|
      installer = "touch #{dir}/engine; printf '#!/bin/sh\\n' > #{dir}/bin/dockerd; #{dir}/bin/chmod 755 #{dir}/bin/dockerd"
      curl = %(for a; do out=$a; done; cat > "$out" <<'X'\n#{installer}\nX)
      env = stubs(dir, docker: "[ -f #{dir}/engine ]", curl: curl, getent: "exit 0", systemctl: "exit 0")
      FileUtils.ln_sf("/bin/sh", "#{dir}/bin/sh")
      out, err, status = run_shell(PrepareServer::DOCKER, env: env)
      assert_equal 0, status, err
      assert_includes out, "DOCKER_OK"
    end
  end

  # `curl | sh` reports the shell's status, so a failed download looked like an
  # install that worked.
  test "a failed Docker download is a failed step" do
    in_a_sandbox do |dir|
      out, _, status = run_shell(PrepareServer::DOCKER, env: stubs(dir, curl: "exit 22", getent: "exit 0", systemctl: "exit 0"))
      refute_equal 0, status
      refute_includes out, "DOCKER_OK"
    end
  end

  test "Docker is installed, started and given its group" do
    in_a_sandbox do |dir|
      # curl's last argument is the file to write; the installer adds `docker`.
      installer = %(printf '#!/bin/sh\\nexit 0\\n' > #{dir}/bin/docker; #{dir}/bin/chmod 755 #{dir}/bin/docker)
      curl = %(for a; do out=$a; done; cat > "$out" <<'X'\n#{installer}\nX)
      env = stubs(dir, curl: curl, getent: "exit 2", groupadd: "exit 0", systemctl: "exit 1", service: "exit 0")
      FileUtils.ln_sf("/bin/sh", "#{dir}/bin/sh")
      out, err, status = run_shell(PrepareServer::DOCKER, env: env)
      assert_equal 0, status, err
      assert_includes out, "DOCKER_OK"
      assert_match(/service docker start/, calls(dir))
      assert_match(/groupadd docker/, calls(dir))
    end
  end

  # A docker that keeps its containers and networks in files. `create` prints the
  # container's name as its id.
  def fake_docker(dir, start: "echo true > #{dir}/$2", create: "echo false > #{dir}/kamal-proxy; echo kamal-proxy")
    <<~SH
      case "$1 $2" in
        "info "*|"info") exit 0 ;;
        "network inspect") [ -f #{dir}/net-$3 ] ;;
        "network create") touch #{dir}/net-$3 ;;
        "network connect") touch #{dir}/joined ;;
        "container inspect")
          for a; do n=$a; done
          case "$*" in *Networks*) [ -f #{dir}/$n ] && echo '{"kamal":{}}' ;; *) cat #{dir}/$n 2>/dev/null || exit 1 ;; esac ;;
        "create "*) #{create} ;;
        "start "*) #{start} ;;
        "port "*) echo 0.0.0.0:443 ;;
        "rm "*) for a; do n=$a; done; rm -f #{dir}/$n ;;
      esac
    SH
  end

  test "the proxy step makes the network, publishes both web ports, and can be repeated" do
    in_a_sandbox do |dir|
      env = stubs(dir, docker: fake_docker(dir), curl: "exit 0")
      2.times do
        out, err, status = run_shell(PrepareServer::PROXY, env: env)
        assert_equal 0, status, err
        assert_includes out, "PROXY_OK"
      end
      runs = calls(dir).lines.grep(/^docker create/)
      assert_equal 1, runs.size, "a running proxy is left alone"
      assert_match(/--publish 80:80 --publish 443:443/, runs.first)
      assert_match(/--network kamal/, runs.first)
      assert_match(/kamal-proxy-config:/, runs.first, "routes and certificates survive a restart")
      assert File.exist?("#{dir}/net-kamal")
      assert_equal "#{PrepareServer::PROXY_VERSION}\n", File.read("#{dir}/.kamal/proxy/image_version")
    end
  end

  test "a stopped proxy is started again, not replaced" do
    in_a_sandbox(files: { "kamal-proxy" => "false\n" }) do |dir|
      _, err, status = run_shell(PrepareServer::PROXY, env: stubs(dir, docker: fake_docker(dir), curl: "exit 0"))
      assert_equal 0, status, err
      assert_match(/docker start kamal-proxy/, calls(dir))
      refute_match(/docker create/, calls(dir))
    end
  end

  test "a proxy that cannot start is removed and reported" do
    in_a_sandbox do |dir|
      docker = fake_docker(dir, start: "echo 'port is already allocated' >&2; exit 125")
      out, err, status = run_shell(PrepareServer::PROXY, env: stubs(dir, docker: docker, curl: "exit 0"))
      refute_equal 0, status
      refute_includes out, "PROXY_OK"
      assert_match(/already allocated/, err)
      refute File.exist?("#{dir}/kamal-proxy"), "a half-made container would block the next try"
    end
  end

  # Docker can fail to answer one question about a container that is there.
  test "a proxy this run did not make is never removed" do
    in_a_sandbox do |dir|
      docker = fake_docker(dir, create: "echo 'name is already in use' >&2; exit 125")
      _, err, status = run_shell(PrepareServer::PROXY, env: stubs(dir, docker: docker, curl: "exit 0"))
      refute_equal 0, status
      assert_match(/already in use/, err)
      refute_match(/^docker rm/, calls(dir))
    end
  end

  test "a proxy that runs outside the apps' network is connected to it" do
    in_a_sandbox(files: { "kamal-proxy" => "true\n" }) do |dir|
      docker = fake_docker(dir).sub("echo '{\"kamal\":{}}'", "echo '{\"bridge\":{}}'")
      _, err, status = run_shell(PrepareServer::PROXY, env: stubs(dir, docker: docker, curl: "exit 0"))
      assert_equal 0, status, err
      assert File.exist?("#{dir}/joined")
    end
  end

  test "a proxy that never answers is a failed step" do
    in_a_sandbox do |dir|
      out, err, status = run_shell(PrepareServer::PROXY, env: stubs(dir, docker: fake_docker(dir), curl: "exit 7"))
      refute_equal 0, status
      refute_includes out, "PROXY_OK"
      assert_match(/did not answer/, err)
    end
  end

  test "deploy without Docker access is said plainly" do
    in_a_sandbox do |dir|
      _, err, status = run_shell(PrepareServer::PROXY, env: stubs(dir, docker: "echo 'permission denied' >&2; exit 1", curl: "exit 0"))
      refute_equal 0, status
      assert_match(/cannot use Docker/, err)
    end
  end

  # ---- the way back -----------------------------------------------------------

  def guard_in(dir, token: "run1", seconds: 0)
    FileUtils.mkdir_p("#{dir}/ssh")
    PrepareServer.guard_script(token, seconds: seconds).gsub(PrepareServer::GUARD_DIR, "#{dir}/guard").gsub(PrepareServer::SSH_DROP_IN, "#{dir}/ssh/10-hardening.conf")
  end

  # setsid runs its command and is waited for, so the test sees what the timer does.
  def guard_stubs(dir, firewall: "inactive")
    env = stubs(dir, ufw: %([ "$1" = status ] && echo "Status: #{firewall}"; exit 0), sshd: "exit 0", systemctl: "exit 0",
                     nohup: 'exec "$@"', setsid: %("$@"; echo done > #{dir}/timer-done), sleep: "[ \"$1\" = 0 ] || exec /bin/sleep 0.1")
    FileUtils.ln_sf("/bin/sh", "#{dir}/bin/sh")
    env
  end

  def wait_for_timer(dir) = 100.times { File.exist?("#{dir}/timer-done") ? break : sleep(0.05) }

  test "with no word from Conductor the server puts back the firewall and SSH it had" do
    in_a_sandbox do |dir|
      out, err, status = run_shell(guard_in(dir, seconds: 1), env: guard_stubs(dir))
      assert_equal 0, status, err
      assert_includes out, "GUARD_OK"
      File.write("#{dir}/ssh/10-hardening.conf", "PermitRootLogin no\n")
      wait_for_timer(dir)
      assert_match(/ufw --force disable/, calls(dir))
      refute File.exist?("#{dir}/ssh/10-hardening.conf")
      assert_match(/systemctl reload ssh/, calls(dir))
      refute File.exist?("#{dir}/guard")
    end
  end

  test "a server that was already hardened keeps its firewall and SSH settings" do
    in_a_sandbox do |dir|
      script = guard_in(dir, seconds: 1)
      File.write("#{dir}/ssh/10-hardening.conf", "PermitRootLogin no\n")
      run_shell(script, env: guard_stubs(dir, firewall: "active"))
      wait_for_timer(dir)
      refute_match(/ufw --force disable/, calls(dir))
      assert File.exist?("#{dir}/ssh/10-hardening.conf")
    end
  end

  test "a login as deploy calls the timer off" do
    in_a_sandbox do |dir|
      env = guard_stubs(dir)
      # The timer starts only after deploy has been in.
      File.write("#{dir}/bin/setsid", "#!/bin/sh\nprintf '%s ' \"$@\" > #{dir}/later\n")
      run_shell(guard_in(dir), env: env)
      100.times { File.exist?("#{dir}/later") ? break : sleep(0.05) }
      out, = run_shell(PrepareServer::REACHED.gsub(PrepareServer::GUARD_DIR, "#{dir}/guard"), env: env)
      assert_includes out, "REACHED_OK"
      File.write("#{dir}/ssh/10-hardening.conf", "PermitRootLogin no\n")
      run_shell(File.read("#{dir}/later"), env: env)
      refute_match(/ufw --force disable/, calls(dir))
      assert File.exist?("#{dir}/ssh/10-hardening.conf")
    end
  end

  # The second run starts from a server the first one half changed. What to go back
  # to is what was there before the first.
  test "a repeated run keeps the first run's way back and silences its timer" do
    in_a_sandbox do |dir|
      env = guard_stubs(dir)
      File.write("#{dir}/bin/setsid", "#!/bin/sh\nprintf '%s ' \"$@\" > #{dir}/later-$(ls #{dir} | grep -c later)\n")
      %w[ls].each { |t| FileUtils.ln_sf("/bin/#{t}", "#{dir}/bin/#{t}") }
      run_shell(guard_in(dir, token: "run1"), env: env)
      100.times { File.exist?("#{dir}/later-0") ? break : sleep(0.05) }
      File.write("#{dir}/bin/ufw", "#!/bin/sh\necho \"ufw $*\" >> #{dir}/calls\necho 'Status: active'\n")
      File.write("#{dir}/ssh/10-hardening.conf", "PermitRootLogin no\n")
      run_shell(guard_in(dir, token: "run2"), env: env)
      100.times { File.exist?("#{dir}/later-1") ? break : sleep(0.05) }

      run_shell(File.read("#{dir}/later-0"), env: env)
      refute_match(/ufw --force disable/, calls(dir), "the first run's timer no longer counts")
      run_shell(File.read("#{dir}/later-1"), env: env)
      assert_match(/ufw --force disable/, calls(dir))
      refute File.exist?("#{dir}/ssh/10-hardening.conf")
    end
  end

  test "a login that comes after the server undid the hardening is not a success" do
    in_a_sandbox do |dir|
      out, err, status = run_shell(PrepareServer::REACHED.gsub(PrepareServer::GUARD_DIR, "#{dir}/guard"), env: guard_stubs(dir))
      refute_equal 0, status
      refute_includes out, "REACHED_OK"
      assert_match(/undid the changes/, err)
    end
  end
end
