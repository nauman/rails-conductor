require "test_helper"

class SshConnectionTest < ActiveSupport::TestCase
  setup do
    user = User.create!(email: "ssh@example.com")
    org = Organization.create_for(user, name: "Acme")
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: org)
    @server = org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.1",
                                  ssh_key: key, ssh_user: "deploy")
  end

  test "host-key verification is enabled (TOFU accept_new), not disabled" do
    opts = SshConnection.new(@server).send(:ssh_options)
    assert_equal :accept_new, opts[:verify_host_key], "must not be :never — that trusts any host key (MITM)"
    assert opts[:user_known_hosts_file].present?, "a managed known_hosts file records/verifies keys"
  end

  test "CONDUCTOR_KNOWN_HOSTS overrides the known_hosts path" do
    original = ENV["CONDUCTOR_KNOWN_HOSTS"]
    ENV["CONDUCTOR_KNOWN_HOSTS"] = File.join(Dir.mktmpdir, "kh")
    assert_equal ENV["CONDUCTOR_KNOWN_HOSTS"], SshConnection.new(@server).send(:ssh_options)[:user_known_hosts_file]
  ensure
    ENV["CONDUCTOR_KNOWN_HOSTS"] = original
  end

  # Net::SSH delivers channel data as ASCII-8BIT. Appending it to a UTF-8 buffer
  # turns the buffer binary, and the crash lands later — when that output is
  # interpolated into a UTF-8 log line:
  #
  #   Unexpected error: incompatible character encodings: UTF-8 and BINARY
  #
  # A real Starrrs deploy died exactly there. The `docker build` had SUCCEEDED;
  # only Conductor's handling of its progress output failed, so a good release
  # was reported as a failed deploy. Short command output never triggers it —
  # only verbose, non-ASCII output like a build.
  test "binary command output is made safe to interpolate into a UTF-8 log" do
    raw = "Step 1/9 : FROM ruby\n\xE2\x94\x80\xE2\x94\x80 progress \xFF\xFE bad bytes".b
    assert_equal Encoding::BINARY, raw.encoding

    clean = SshConnection.utf8(raw)

    assert_equal Encoding::UTF_8, clean.encoding
    assert clean.valid_encoding?, "must be safe to concatenate"
    assert_nothing_raised { "log: #{clean}" }
    assert_includes clean, "Step 1/9"
    assert_includes clean, "progress", "valid UTF-8 must survive, not be stripped wholesale"
  end

  test "valid UTF-8 passes through unchanged" do
    assert_equal "héllo ✓", SshConnection.utf8("héllo ✓")
  end

  test "nil output does not blow up" do
    assert_equal "", SshConnection.utf8(nil)
  end

  # Hand Net::SSH.start a fake session. The suite-wide guard (NoRealSshInTests) is
  # prepended ahead of any stub, so it is lifted for the block — the stub below it
  # still guarantees nothing real connects.
  def with_session(session)
    Net::SSH.stub(:start, ->(*, **, &blk) { blk ? blk.call(session) : session }) do
      original, ENV["ALLOW_TEST_SSH"] = ENV["ALLOW_TEST_SSH"], "1"
      yield
    ensure
      ENV["ALLOW_TEST_SSH"] = original
    end
  end

  # A Net::SSH session whose command never exits — the shape of a runner script
  # that outlives the request. It emits one chunk, then stays active forever.
  class HungSession
    attr_reader :shut_down

    class Channel
      def initialize = @handlers = {}
      def exec(_cmd) = yield(self, true)
      def on_data(&blk) = @handlers[:data] = blk
      def on_extended_data(&blk) = nil
      def on_request(_name, &blk) = @handlers[:exit] = blk
      def active? = !@finished
      # exit-status and channel close are separate messages; a remote can send the
      # first and never the second.
      def finish(code, close: true)
        @handlers[:exit].call(self, Struct.new(:read_long).new(code))
        @finished = close
      end
      def drop = @finished = true
      def emit(data) = @handlers[:data].call(self, data)
    end

    def open_channel
      @channel = Channel.new
      yield @channel
      @channel.emit("partial output\n".b)
      @channel
    end

    def channel = @channel

    # Net::SSH's Session#loop runs one more process(0) AFTER the predicate turns
    # false; packets dispatched there can complete the channel.
    def loop(_wait = nil)
      while block_given? && yield
        sleep 0.01
      end
      @final_pass&.call
    end

    def finish_in_final_pass(exit_code, close: true)
      @final_pass = -> { @channel.finish(exit_code, close:) }
    end

    def finish_without_status = @final_pass = -> { @channel.drop }

    def shutdown! = @shut_down = true
    def closed? = !!@shut_down
  end

  test "a command that outlives its timeout returns timed_out with the output so far" do
    session = HungSession.new
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    res = with_session(session) { SshConnection.new(@server).execute_with_status("sleep 999", timeout: 0.2) }

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2, "must stop waiting, not hang"
    assert res[:timed_out]
    refute res[:success]
    assert_nil res[:exit_code], "no exit status arrived — do not invent one"
    assert_equal "partial output\n", res[:output]
    assert session.shut_down, "must not wait on a graceful close the remote may never send"
  end

  test "an exit status that lands in the loop's final pass is a completion, not a timeout" do
    session = HungSession.new
    session.finish_in_final_pass(0)

    res = with_session(session) { SshConnection.new(@server).execute_with_status("true", timeout: 0.2) }

    refute res[:timed_out], "the command finished — reporting a timeout invites a blind retry"
    assert res[:success]
    assert_equal 0, res[:exit_code]
  end

  test "with a timeout, a command that ends with no exit status is not a success" do
    session = HungSession.new
    session.finish_without_status

    res = with_session(session) { SshConnection.new(@server).execute_with_status("true", timeout: 0.2) }

    refute res[:success], "a killed remote shell sends no exit status"
    refute res[:timed_out]
    assert_nil res[:exit_code]
    assert_match(/without an exit status/, res[:error])
    assert_equal "partial output\n", res[:output]
  end

  # A real socket, because the hang is inside net-ssh: it polls the key exchange
  # with no timeout, so `timeout: 10` in ssh_options never applied to it. Drives the
  # real transport (where the handshake happens): Net::SSH.start itself cannot be
  # called once any test has stubbed it under the suite's no-real-SSH guard.
  test "a host that stalls during key exchange cannot outlast the timeout" do
    listener = TCPServer.new("127.0.0.1", 0)
    host = Thread.new { (sock = listener.accept).write("SSH-2.0-stalled\r\n") && sleep }
    ssh = SshConnection.new(@server)
    handshake = ->(*, **) { Net::SSH::Transport::Session.new("127.0.0.1", port: listener.addr[1], timeout: 10, logger: Logger.new(nil)) }
    original, ENV["ALLOW_TEST_SSH"] = ENV["ALLOW_TEST_SSH"], "1"
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    res = Timeout.timeout(10) do
      Net::SSH.stub(:start, handshake) { ssh.execute_with_status("true", timeout: 0.5) }
    end

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 3
    refute res[:success]
    refute res[:timed_out], "nothing was started, so nothing may still be running"
    assert_match(/command was not started/, res[:error])
  ensure
    ENV["ALLOW_TEST_SSH"] = original
    host&.kill
    listener&.close
  end

  test "an exit status with no channel close keeps its result and does not wait forever for the close" do
    session = HungSession.new
    session.finish_in_final_pass(0, close: false)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    res = with_session(session) { SshConnection.new(@server).execute_with_status("true", timeout: 0.2) }

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, SshConnection::DRAIN_GRACE + 2
    assert res[:success]
    assert_equal 0, res[:exit_code]
    assert session.shut_down, "a close that never comes is abandoned, not awaited"
  end

  test "without a timeout, a command that completes is unaffected" do
    session = Object.new
    def session.open_channel
      ch = Object.new
      def ch.exec(_c) = yield(self, true)
      def ch.on_data(&blk) = (@d = blk)
      def ch.on_extended_data(&) = nil
      def ch.on_request(_n, &blk) = blk.call(self, Struct.new(:read_long).new(0))
      def ch.active? = false
      yield ch
      ch.instance_variable_get(:@d).call(ch, "done\n")
      ch
    end
    def session.loop(_w = nil) = (yield if block_given?)

    res = with_session(session) { SshConnection.new(@server).execute_with_status("true") }

    assert res[:success]
    refute res[:timed_out]
    assert_equal "done\n", res[:output]
  end

  # What a remote command says before it ends, and how: a number, or nil when a signal
  # ended it, which sends no exit status.
  class EndedChannel
    def initialize(status) = (@status = status)
    def exec(_command) = yield(self, true)
    def on_data = yield(self, "half an answer\n")
    def on_extended_data = nil
    def on_request(name) = (yield(self, Struct.new(:read_long).new(@status)) if name == "exit-status" && @status)
    def wait = nil
    def active? = false
  end

  def ending_with(status)
    session = Object.new
    session.define_singleton_method(:open_channel) { |&block| EndedChannel.new(status).tap(&block) }
    session.define_singleton_method(:loop) { |_wait = nil, &block| block&.call }
    with_session(session) { yield SshConnection.new(@server) }
  end

  test "without a timeout too, a command that ended without an exit status did not succeed" do
    { 0 => true, 3 => false, nil => false }.each do |status, success|
      ending_with(status) do |ssh|
        result = ssh.execute_with_status("docker ps -q")
        assert_equal [ success, status, "half an answer\n" ], result.values_at(:success, :exit_code, :stdout)
        assert_equal({ success: success, exit_code: status }, ssh.execute_stream("docker pull shop"))
      end
    end
    ending_with(nil) { |ssh| ssh.execute_stream("docker pull shop"); assert_match(/without an exit status/, ssh.error) }
  end
end
