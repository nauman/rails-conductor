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

    def script(text) = text.gsub("/var/lib/", "#{dir}/var/lib/").gsub("/etc/", "#{dir}/etc/")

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
      assert_match(/systemctl reload ssh/, host.read("calls"))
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
      refute_equal 0, on(host, SshWayBack::GATE).last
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
      assert_equal 0, on(host, SshWayBack::GATE).last
      host.time_is_up!
      restore(host)
      _, err, status = on(host, "#{SshWayBack::GATE}touch #{dir}/hardened")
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
end
