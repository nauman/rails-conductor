require "test_helper"
require Rails.root.join("lib/kamal_ext/registry_stdin_login").to_s

# Kamal's registry login put the password on argv (`docker login -u … -p …`), on the
# control machine and on every fleet host, every deploy. These tests RUN the login
# Conductor now renders: a stand-in `docker` records its argv and its stdin, so what
# is asserted is what a real `docker login` would have received.
class KamalRegistryStdinLoginTest < ActiveSupport::TestCase
  SECRET = "dckr_pat_s3cr3t-'quote\"-$(touch pwned)".freeze

  Registry = Struct.new(:server, :username, :password, :local, keyword_init: true) do
    def local? = local
  end
  Config = Struct.new(:registry)

  def login_command(password: SECRET)
    Kamal::Commands::Registry.new(Config.new(Registry.new(server: "docker.io", username: "hub-user",
                                                          password: password, local: false))).login
  end

  test "is written for the Kamal Conductor bundles, and says so when that changes" do
    assert_equal KamalExt::RegistryStdinLogin::KAMAL_VERSION, Kamal::VERSION,
                 "Kamal changed: re-read Kamal::Commands::Registry#login before bumping the pin"
  end

  test "the login command carries no password, only --password-stdin" do
    cmd = login_command
    args = cmd[0..-2].map(&:to_s)

    assert_equal [ "docker", "login", "docker.io", "-u" ], args.first(4)
    assert_includes args, "--password-stdin"
    refute_includes args, "-p"
    refute(args.any? { |a| a.include?("s3cr3t") }, "password leaked into the command")
    assert_kind_of KamalExt::RegistryStdinLogin::StdinSecret, cmd.last[:stdin_data]
  end

  test "the carried password never prints, even when inspected" do
    secret = login_command.last[:stdin_data]

    refute_includes secret.to_s, "s3cr3t"
    refute_includes secret.inspect, "s3cr3t"
    refute_includes login_command.inspect, "s3cr3t"
  end

  test "a local registry still needs no login" do
    cmd = Kamal::Commands::Registry.new(Config.new(Registry.new(server: "localhost:5555", local: true))).login

    assert_nil cmd
  end

  test "run locally, docker receives the password on stdin and never in argv, and the log never shows it" do
    in_a_sandbox do |dir|
      fake_docker(dir)
      log = StringIO.new
      ok = with_sshkit_output(log) do
        with_path(dir) do
          command = login_command
          SSHKit::Backend::Local.new { execute(*command) }.run
        end
      end

      assert ok
      assert_equal SECRET, File.binread("#{dir}/stdin")
      argv = File.read("#{dir}/argv")
      assert_includes argv, "--password-stdin"
      refute_includes argv, "s3cr3t"
      refute_includes log.string, "s3cr3t"
      refute File.exist?("#{dir}/pwned"), "the password was interpreted by a shell"
    end
  end

  test "a failed login fails the step, still without the password" do
    in_a_sandbox do |dir|
      fake_docker(dir, exit_status: 1)
      log = StringIO.new
      error = assert_raises(SSHKit::Command::Failed) do
        with_sshkit_output(log) do
          with_path(dir) do
            command = login_command
            SSHKit::Backend::Local.new { execute(*command) }.run
          end
        end
      end

      refute_includes error.message, "s3cr3t"
      refute_includes log.string, "s3cr3t"
    end
  end

  test "commands without stdin_data run exactly as SSHKit runs them" do
    in_a_sandbox do |dir|
      SSHKit::Backend::Local.new { execute(:sh, "-c", "'printf ok > #{dir}/out'") }.run

      assert_equal "ok", File.read("#{dir}/out")
    end
  end

  # Over SSH the password is channel DATA on the encrypted session, written after
  # the exec request — never part of it — and no pty is requested, because a tty
  # echoes its input back as output, into the deploy log.
  test "over SSH the password is sent as channel data, the exec request has none, and no pty is asked for" do
    channel = FakeChannel.new(exit_status: 0)
    backend = SSHKit::Backend::Netssh.new(SSHKit::Host.new("deploy@192.0.2.10"))
    backend.define_singleton_method(:with_ssh) { |&blk| blk.call(FakeSession.new(channel)) }

    previous = SSHKit::Backend::Netssh.config.pty
    SSHKit::Backend::Netssh.config.pty = true # even when SSHKit is told to use one
    command = login_command
    assert backend.instance_exec { execute(*command) }

    assert_equal [ SECRET ], channel.sent
    assert channel.eof
    refute channel.pty, "a pty would echo the password into the log"
    refute_includes channel.exec_command, "s3cr3t"
    assert_includes channel.exec_command, "--password-stdin"
  ensure
    SSHKit::Backend::Netssh.config.pty = previous
  end

  test "over SSH a refused login fails the step" do
    channel = FakeChannel.new(exit_status: 1)
    backend = SSHKit::Backend::Netssh.new(SSHKit::Host.new("deploy@192.0.2.10"))
    backend.define_singleton_method(:with_ssh) { |&blk| blk.call(FakeSession.new(channel)) }
    command = login_command

    assert_raises(SSHKit::Command::Failed) { backend.instance_exec { execute(*command) } }
  end

  test "Conductor runs every Kamal command through the launcher that loads this" do
    assert_match %r{bundle exec ruby \S*lib/kamal_ext/exe/kamal\z}, KamalCommand.executable
    launcher = File.read(Rails.root.join("lib/kamal_ext/exe/kamal"))
    assert_includes launcher, %(require_relative "../registry_stdin_login")
  end

  private

  # A `docker` that records what it was given: argv to one file, stdin to another.
  def fake_docker(dir, exit_status: 0)
    path = File.join(dir, "docker")
    File.write(path, <<~SH)
      #!/bin/sh
      printf '%s\\n' "$@" > "#{dir}/argv"
      cat > "#{dir}/stdin"
      exit #{exit_status}
    SH
    File.chmod(0o755, path)
  end

  def with_path(dir)
    previous = ENV["PATH"]
    ENV["PATH"] = "#{dir}:#{previous}"
    yield
  ensure
    ENV["PATH"] = previous
  end

  def with_sshkit_output(io)
    previous_output = SSHKit.config.output
    previous_verbosity = SSHKit.config.output_verbosity
    SSHKit.config.output = SSHKit::Formatter::Pretty.new(io)
    SSHKit.config.output_verbosity = Logger::DEBUG
    yield
  ensure
    SSHKit.config.output = previous_output
    SSHKit.config.output_verbosity = previous_verbosity
  end

  class FakeChannel
    attr_reader :sent, :eof, :pty, :exec_command

    def initialize(exit_status:)
      @exit_status = exit_status
      @sent = []
    end

    def request_pty(*) = (@pty = true)
    def send_data(data) = @sent << data
    def eof! = (@eof = true)
    def on_data(&) = nil
    def on_extended_data(&) = nil
    def on_request(name, &blk) = (@exit_request = blk if name == "exit-status")
    def wait = @exit_request&.call(self, ExitData.new(@exit_status))

    def exec(command)
      @exec_command = command
      yield self, true
    end
  end

  ExitData = Struct.new(:status) do
    def read_long = status
  end

  class FakeSession
    def initialize(channel) = (@channel = channel)
    def open_channel = yield(@channel)
    def loop = nil
  end
end
