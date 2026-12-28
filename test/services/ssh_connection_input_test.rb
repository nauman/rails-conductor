require "test_helper"
require "etc"
require "open3"
require "socket"

# What a command reads on its standard input, over a real SSH connection: sshd on this
# machine's loopback, for as long as a test takes, with a key that is made for it. Whether
# the input arrives, and ends, is decided inside net-ssh and the server. A fake would only
# say that it was asked to send it.
class SshConnectionInputTest < ActiveSupport::TestCase
  SSHD = %w[/usr/sbin/sshd /usr/local/sbin/sshd].find { |path| File.executable?(path) }
  # Taken before any test runs: below the guard that refuses real connections, and before
  # a stub replaces it.
  REAL_START = Net::SSH.method(:start).super_method

  # More than one SSH window (2 MB in net-ssh, and in OpenSSH), so it cannot be sent at once.
  LARGE = ("0123456789abcdef" * 64 * 1024 * 3).freeze

  # Without a deadline, and with one that is far away: two ways through the same method.
  WAYS = { "without a deadline" => {}, "with a deadline" => { timeout: 30 } }.freeze

  setup do
    skip "no sshd on this machine" unless SSHD
    @dir = Dir.mktmpdir
    %w[host user].each { |name| run!("ssh-keygen", "-q", "-t", "ecdsa", "-m", "PEM", "-N", "", "-f", path(name)) }
    @port = free_port
    File.write(path("config"), <<~CONFIG)
      Port #{@port}
      ListenAddress 127.0.0.1
      HostKey #{path("host")}
      AuthorizedKeysFile #{path("user.pub")}
      PidFile none
      StrictModes no
      PasswordAuthentication no
      KbdInteractiveAuthentication no
    CONFIG
    @sshd = Process.spawn(SSHD, "-D", "-e", "-f", path("config"), out: path("log"), err: path("log"))
    wait_for_sshd

    org = Organization.create_for(User.create!(email: "input@example.com"), name: "Acme")
    key = SshKey.create!(name: "k", private_key: File.read(path("user")), organization: org)
    @server = org.servers.create!(name: "box", status: "online", ip_address: "127.0.0.1", ssh_port: @port,
                                  ssh_key: key, ssh_user: Etc.getpwuid.name)
  end

  teardown do
    if @sshd
      Process.kill("TERM", @sshd)
      Process.wait(@sshd)
    end
    FileUtils.remove_entry(@dir) if @dir
  end

  WAYS.each do |way, options|
    # `cat` ends when its input does, so an answer at all means that the end was sent.
    test "#{way}, a command gets its input and the end of it" do
      res = over_ssh("cat; echo done", input: "first\nsecond\n", **options)
      assert_equal [ true, 0, "first\nsecond\ndone\n" ], res.values_at(:success, :exit_code, :stdout), res.inspect
      refute res[:timed_out]
    end

    test "#{way}, an empty input is one that ends at once" do
      assert_equal "done\n", over_ssh("cat; echo done", input: "", **options)[:stdout]
    end

    test "#{way}, input larger than the SSH window arrives whole" do
      res = over_ssh("cksum", input: LARGE, **options)
      expected, = Open3.capture2("cksum", stdin_data: LARGE)
      assert_equal expected, res[:stdout], res.inspect
    end

    test "#{way}, a command that fails without reading its input says so" do
      res = over_ssh("echo no >&2; exit 7", input: "x\n", **options)
      assert_equal [ false, 7, "no\n" ], res.values_at(:success, :exit_code, :stderr), res.inspect
    end

    test "#{way}, the storage command reads both keys and they are in no command line" do
      credential = Struct.new(:api_key, :api_secret).new("the-key", "the-secret")
      vendor = Struct.new(:region, :endpoint) { def region(_) = "eu-1"; def endpoint(_) = nil }.new
      command = StorageCommand.new(nil, vendor, credential)
      # `aws` as a function: the rest of the line is what a server gets.
      line = "aws() { echo \"$AWS_ACCESS_KEY_ID $AWS_SECRET_ACCESS_KEY $*\"; }; #{command.line("s3", "ls")}"
      assert_equal "the-key the-secret s3 ls\n", over_ssh("sh -c #{Shellwords.escape(line)}", input: command.keys, **options)[:stdout]
      assert_no_match(/the-(key|secret)/, line)
    end
  end

  test "a deadline ends the wait for a command that has read its input and does not finish" do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    res = over_ssh("cat; exec sleep 20", input: "all of it\n", timeout: 3)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
    assert_equal [ false, true, nil, "all of it\n" ], res.values_at(:success, :timed_out, :exit_code, :stdout), res.inspect
  end

  test "a deadline ends the wait for a command that never reads its input" do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    res = over_ssh("exec sleep 20", input: LARGE, timeout: 3)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
    assert res[:timed_out], res.inspect
  end

  test "with a deadline, a command that is killed after its input is not a success" do
    res = over_ssh("sh -c 'cat; kill -9 $PPID'; echo not reached", input: "x\n", timeout: 30)
    assert_equal [ false, nil ], res.values_at(:success, :exit_code), res.inspect
    assert_match(/without an exit status/, res[:error])
  end

  private

  def over_ssh(command, **options)
    before = ENV.to_h.slice("ALLOW_TEST_SSH", "CONDUCTOR_KNOWN_HOSTS")
    ENV.update("ALLOW_TEST_SSH" => "1", "CONDUCTOR_KNOWN_HOSTS" => path("known_hosts"))
    ssh = SshConnection.new(@server)
    Net::SSH.stub(:start, REAL_START) do
      # A wait that never ends is what these tests look for.
      Timeout.timeout(45) { ssh.with_only_stored_key { ssh.execute_with_status(command, **options) } }
    end
  ensure
    %w[ALLOW_TEST_SSH CONDUCTOR_KNOWN_HOSTS].each { |name| ENV[name] = before[name] }
  end

  def path(name) = File.join(@dir, name)

  def run!(*command)
    said, status = Open3.capture2e(*command)
    raise "#{command.first}: #{said}" unless status.success?
  end

  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server&.close
  end

  def wait_for_sshd
    100.times do
      return TCPSocket.new("127.0.0.1", @port).close
    rescue Errno::ECONNREFUSED
      flunk "sshd did not start: #{File.read(path("log"))}" if Process.wait(@sshd, Process::WNOHANG).tap { |pid| @sshd = nil if pid }
      sleep 0.05
    end
    flunk "sshd does not answer: #{File.read(path("log"))}"
  end
end
