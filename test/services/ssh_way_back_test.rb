require "test_helper"

# The server undoes a change to its firewall and SSH that nobody could log in after.
# Every part is the real script, run under /bin/sh with the host's paths in a sandbox.
class SshWayBackTest < ActiveSupport::TestCase
  SSH_FILE = SshWayBack::FILES.first
  DEFAULTS = "/etc/default/ufw".freeze

  # A host in a directory: ufw keeps its state in a file, systemctl only records.
  class Host
    attr_reader :dir

    def initialize(dir, firewall: "inactive")
      @dir = dir
      %w[bin etc/ssh/sshd_config.d etc/ufw etc/default etc/systemd/system var/lib].each { |d| FileUtils.mkdir_p("#{dir}/#{d}") }
      write("etc/ufw/firewall", "Status: #{firewall}\n")
      tool "sudo", 'shift; exec "$@"'
      tool "id", "echo 0"
      tool "sleep", "exit 0"
      tool "service", "exit 0"
      tool "systemctl", "exit 0"
      tool "systemd-run", 'while [ "$1" != /bin/sh ]; do shift; done; exec "$@"'
      tool "ufw", <<~SH
        case "$*" in
          status) cat #{dir}/etc/ufw/firewall ;;
          *disable) echo "Status: inactive" > #{dir}/etc/ufw/firewall ;;
          *enable) echo "Status: active" > #{dir}/etc/ufw/firewall ;;
        esac
      SH
    end

    def tool(name, body)
      write("bin/#{name}", "#!/bin/sh\necho \"#{name} $*\" >> #{dir}/calls\n#{body}\n")
      File.chmod(0o755, "#{dir}/bin/#{name}")
    end

    def path(file) = File.join(dir, file)
    def write(file, text) = File.write(path(file), text)
    def read(file) = File.read(path(file))
    def exist?(file) = File.exist?(path(file))
    def env = { "PATH" => "#{dir}/bin:/usr/bin:/bin" }
    def firewall_on? = read("etc/ufw/firewall").include?("Status: active")

    # A guarded change is encoded, so its paths are inside.
    def script(text)
      place(text).gsub(/echo (\S{60,}) \| base64 -d/) { "echo #{[ place($1.unpack1("m0")) ].pack("m0")} | base64 -d" }
    end

    def place(text) = text.gsub("/var/lib/", "#{dir}/var/lib/").gsub("/etc/", "#{dir}/etc/")

    # What HardenServer does to these files.
    def harden!
      write(SSH_FILE, "PermitRootLogin no\n")
      write(DEFAULTS, "DEFAULT_INPUT_POLICY=\"DROP\"\n")
      write("etc/ufw/firewall", "Status: active\n")
    end

    def state = "var/lib/conductor-prepare"
    def time_is_up! = write("#{state}/deadline", "0\n")
  end

  def on(host, text) = run_shell(host.script(text), env: host.env)
  def restore(host) = run_shell(host.read("#{host.state}/undo.sh"), env: host.env)

  def armed_host(dir, **options)
    host = Host.new(dir, **options)
    yield host if block_given?
    out, err, status = on(host, SshWayBack::ARM)
    assert_equal 0, status, err
    assert_includes out, "GUARD_OK"
    host
  end

  test "with no word from Conductor the server goes back to what it had" do
    in_a_sandbox do |dir|
      host = armed_host(dir) { |h| h.write(DEFAULTS, "DEFAULT_INPUT_POLICY=\"ACCEPT\"\n") }
      host.harden!
      host.time_is_up!
      restore(host)
      refute host.firewall_on?
      refute host.exist?(SSH_FILE)
      assert_match(/ACCEPT/, host.read(DEFAULTS))
      assert_match(/systemctl try-reload-or-restart ssh/, host.read("calls"))
      refute host.exist?(host.state)
      refute host.exist?(SshWayBack::UNIT_FILE)
    end
  end

  # The case a yes/no record cannot bring back: the port sshd listens on.
  test "SSH settings and a firewall that were there come back as they were" do
    in_a_sandbox do |dir|
      host = armed_host(dir, firewall: "active") { |h| h.write(SSH_FILE, "Port 2222\n") }
      host.harden!
      host.time_is_up!
      restore(host)
      assert_equal "Port 2222\n", host.read(SSH_FILE)
      assert host.firewall_on?
    end
  end

  test "it is a unit that starts again with the server, and a failure to start it is a refusal" do
    in_a_sandbox do |dir|
      host = armed_host(dir)
      assert_match(/WantedBy=multi-user.target/, host.read(SshWayBack::UNIT_FILE))
      assert_match(/systemctl enable #{SshWayBack::UNIT}/, host.read("calls"))
    end
    in_a_sandbox do |dir|
      host = Host.new(dir)
      host.tool "systemctl", '[ "$1" != is-active ]'
      out, err, status = on(host, SshWayBack::ARM)
      refute_equal 0, status
      refute_includes out, "GUARD_OK"
      assert_match(/could not start its own way back/, err)
      refute_equal 0, on(host, SshWayBack.guard("true")).last
    end
  end

  test "a login as deploy stops the clock" do
    in_a_sandbox do |dir|
      host = armed_host(dir)
      undo = host.read("#{host.state}/undo.sh")
      host.harden!
      out, err, status = on(host, SshWayBack::REACHED)
      assert_equal 0, status, err
      assert_includes out, "REACHED_OK"
      run_shell(undo, env: host.env)
      assert host.firewall_on?
      assert host.exist?(SSH_FILE)
    end
  end

  test "after the time is up nothing more is hardened, and a late login is not a success" do
    in_a_sandbox do |dir|
      host = armed_host(dir)
      assert_equal 0, on(host, SshWayBack.guard("true")).last
      host.time_is_up!
      restore(host)
      _, err, status = on(host, SshWayBack.guard("touch #{dir}/hardened"))
      refute_equal 0, status
      assert_match(/nothing more was changed/, err)
      refute host.exist?("hardened")

      out, err, status = on(host, SshWayBack::REACHED)
      refute_equal 0, status
      refute_includes out, "REACHED_OK"
      assert_match(/undid the changes/, err)
    end
  end

  test "a second run keeps the first run's copies" do
    in_a_sandbox do |dir|
      host = armed_host(dir) { |h| h.write(SSH_FILE, "Port 2222\n") }
      host.harden!
      on(host, SshWayBack::ARM)
      host.time_is_up!
      restore(host)
      assert_equal "Port 2222\n", host.read(SSH_FILE)
      refute host.firewall_on?
    end
  end

  test "a restore that a reboot cut short is finished" do
    in_a_sandbox do |dir|
      host = armed_host(dir)
      host.harden!
      FileUtils.mv(host.path("#{host.state}/armed"), host.path("#{host.state}/firing"))
      restore(host)
      refute host.firewall_on?
      refute host.exist?(SSH_FILE)
    end
  end

  test "a firewall that cannot be read is a refusal, since there would be nothing to go back to" do
    in_a_sandbox do |dir|
      host = Host.new(dir)
      host.tool "ufw", "exit 1"
      _, err, status = on(host, SshWayBack::ARM)
      refute_equal 0, status
      assert_match(/could not read the firewall/, err)
    end
  end

  test "a restore that fails keeps its copies and is tried again" do
    in_a_sandbox do |dir|
      host = armed_host(dir, firewall: "active") { |h| h.write(SSH_FILE, "Port 2222\n") }
      assert_match(/Restart=on-failure/, host.read(SshWayBack::UNIT_FILE))
      host.harden!
      host.time_is_up!
      ufw = host.read("bin/ufw")
      host.tool "ufw", '[ "$2" != enable ]'
      refute_equal 0, restore(host).last
      assert host.exist?("#{host.state}/saved")

      host.write("bin/ufw", ufw)
      assert_equal 0, restore(host).last
      assert host.firewall_on?
      assert_equal "Port 2222\n", host.read(SSH_FILE)
      refute host.exist?(host.state)
    end
  end

  test "copies from an attempt whose clock never started are not used later" do
    in_a_sandbox do |dir|
      host = Host.new(dir)
      works = host.read("bin/systemctl")
      # Neither a failed reload nor a clock that is not running leaves one to go on from.
      host.tool "systemctl", '[ "$1" != is-active ] && [ "$1" != daemon-reload ]'
      refute_equal 0, on(host, SshWayBack::ARM).last

      host.write(SSH_FILE, "Port 2222\n")
      host.write("bin/systemctl", works)
      on(host, SshWayBack::ARM)
      host.harden!
      host.time_is_up!
      restore(host)
      assert_equal "Port 2222\n", host.read(SSH_FILE)
    end
  end

  # A change that looked at the clock in time, and then stalled, is still running.
  test "the change is ended before anything is restored, and nothing it does later counts" do
    in_a_sandbox do |dir|
      host = armed_host(dir)
      host.time_is_up!
      File.write(host.path("calls"), "")
      restore(host)
      calls = host.read("calls").lines.map(&:strip)
      ended = calls.index("systemctl kill --signal=KILL #{SshWayBack::CHANGE_UNIT}")
      assert ended, calls.inspect
      assert_operator calls.index("systemctl stop #{SshWayBack::CHANGE_UNIT}"), :<, calls.index("ufw --force disable")
    end
  end

  # systemd counts the end by a plain stop as success, and the older run would go on.
  test "a new run kills what an older one is still changing" do
    in_a_sandbox do |dir|
      calls = armed_host(dir).read("calls").lines.map(&:strip)
      assert_operator calls.index("systemctl kill --signal=KILL #{SshWayBack::CHANGE_UNIT}"), :<, calls.index("ufw status")
    end
  end

  test "a restore cut off while it was tidying up does not stand in the way of the next run" do
    in_a_sandbox do |dir|
      host = armed_host(dir)
      host.harden!
      host.time_is_up!
      undo = host.read("#{host.state}/undo.sh")
      run_shell(undo[0...undo.index("systemctl disable")], env: host.env)
      assert host.exist?(SshWayBack::UNIT_FILE)
      assert_match(%r{ConditionPathExists=.*/conductor-prepare/undo.sh}, host.read(SshWayBack::UNIT_FILE))

      assert_includes on(host, SshWayBack::ARM).first, "GUARD_OK"
    end
  end

  test "a change that systemd could not end is undone by the second pass" do
    in_a_sandbox do |dir|
      host = armed_host(dir)
      host.time_is_up!
      host.tool "sleep", "echo 'Status: active' > #{dir}/etc/ufw/firewall"
      restore(host)
      refute host.firewall_on?
    end
  end

  # The clock runs out while a second run is looking whether there is one.
  test "a second run never takes the hardened files for the ones to go back to" do
    in_a_sandbox do |dir|
      host = armed_host(dir) { |h| h.write(SSH_FILE, "Port 2222\n") }
      host.harden!
      host.tool "mkdir", "/bin/mkdir \"$@\"; [ ! -e #{host.path(host.state)}/armed ] || mv #{host.path(host.state)}/armed #{host.path(host.state)}/firing"
      out, err, status = on(host, SshWayBack::ARM)
      refute_equal 0, status
      refute_includes out, "GUARD_OK"
      assert_match(/still undoing an earlier run/, err)
      restore(host)
      assert_equal "Port 2222\n", host.read(SSH_FILE)
    end
  end

  test "a guarded change runs as root in its own unit, keeps quotes, and reports how it ended" do
    in_a_sandbox do |dir|
      host = armed_host(dir)
      host.tool "sudo", "exit 9" # never needed inside
      out, _, status = run_shell(host.script(SshWayBack.guard(%(set -e\nsudo printf '%s|%s' "it's" "$SSH_CLIENT"\n(exit 7)))), env: host.env.merge("SSH_CLIENT" => "192.0.2.9 1 22"))
      assert_equal "it's|192.0.2.9 1 22", out
      assert_equal 7, status
      assert_match(/systemd-run .*--unit=#{SshWayBack::CHANGE_UNIT}/, host.read("calls"))
    end
  end

  test "both changes that can shut a login out are guarded, and the package install is not" do
    server = Server.new(name: "x", ip_address: "192.0.2.1")
    wrapped = []
    script = HardenServer.new(server, guard: ->(change) { wrapped << change; "GUARDED\n" }).firewall_script
    assert_match(/apt-get install .*\nGUARDED\n\z/, script)
    assert_no_match(/ufw (allow|--force)/, script)
    assert_match(/ufw allow.*ufw --force enable/m, wrapped.sole)
    assert_no_match(/apt-get/, wrapped.sole)

    assert_no_match(/conductor-prepare/, HardenServer.new(server).firewall_script)
    guarded = HardenServer.new(server, guard: SshWayBack.method(:guard)).firewall_script
    assert_equal 0, run_shell("sh -n <<'X'\n#{guarded}\nX").last
  end
end
