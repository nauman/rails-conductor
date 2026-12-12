# Kamal logs in to the image registry with the password ON THE COMMAND LINE.
#
# Kamal 2.10's Kamal::Commands::Registry#login renders
#   docker login <server> -u <user> -p <password>
# and runs it on the control machine (before a push) and on every host (before a
# pull). `sensitive` keeps the value out of Kamal's own log, but not out of argv:
# for the life of each login the password is readable in the process table of the
# control machine and of every fleet host, by anything that lists processes or
# records commands. Docker says so itself on every deploy:
#   "WARNING! Using --password via the CLI is insecure. Use --password-stdin."
#
# Kamal has no option for this, so Conductor runs Kamal through lib/kamal_ext/exe/kamal,
# which loads this file first. It changes two things and nothing else:
#
#   1. The login command becomes `docker login <server> -u <user> --password-stdin`,
#      carrying the password beside the command as an SSHKit option (stdin_data),
#      never inside it. Every Kamal call site — build, deploy, proxy, accessory,
#      app, registry — executes `*KAMAL.registry.login`, so they all get it.
#   2. SSHKit's local and SSH backends write stdin_data to the command's stdin and
#      close it. Over SSH that is channel data on the encrypted session, not part of
#      the exec request; locally it is a pipe. Neither is an argument anywhere.
#
# A command without stdin_data takes SSHKit's own path untouched.
#
# NO PTY for these commands, even if SSHKit is configured to request one: a tty
# echoes what is written to it back as output, which would put the password in the
# deploy log — the exposure this file exists to remove, moved somewhere else.
#
# Pinned to the Kamal version it was written against; a Kamal upgrade must re-read
# Kamal::Commands::Registry#login and update this (test/lib/kamal_registry_stdin_login_test.rb
# fails until it does).
require "kamal"
require "sshkit"
require "open3"

module KamalExt
  module RegistryStdinLogin
    KAMAL_VERSION = "2.10.1"

    # The password, wrapped so that nothing which stringifies or inspects an SSHKit
    # command's options (a log line, an exception message, a debugger) can print it.
    class StdinSecret
      def initialize(value) = (@value = value.to_s)
      def reveal = @value
      def to_s = "[REDACTED]"
      def inspect = "#<StdinSecret [REDACTED]>"
      def empty? = @value.empty?
    end

    module RegistryCommand
      def login(registry_config: nil)
        registry_config ||= config.registry
        return if registry_config.local?

        docker(:login,
               registry_config.server,
               "-u", sensitive(Kamal::Utils.escape_shell_value(registry_config.username)),
               "--password-stdin") << { stdin_data: StdinSecret.new(registry_config.password) }
      end
    end

    def self.stdin_for(cmd)
      secret = cmd.options[:stdin_data]
      secret.is_a?(StdinSecret) ? secret : nil
    end

    module LocalBackend
      private

      def execute_command(cmd)
        secret = RegistryStdinLogin.stdin_for(cmd)
        return super unless secret

        output.log_command_start(cmd.with_redaction)
        cmd.started = Time.now
        Open3.popen3(cmd.to_command) do |stdin, stdout, stderr, wait_thr|
          begin
            stdin.write(secret.reveal)
          rescue Errno::EPIPE
            # The command exited without reading its input; its exit status says why.
          ensure
            stdin.close
          end
          readers = { stdout: stdout, stderr: stderr }.map do |stream, io|
            Thread.new do
              while (line = io.gets)
                stream == :stdout ? cmd.on_stdout(stdin, line) : cmd.on_stderr(stdin, line)
                output.log_command_data(cmd, stream, line)
              end
            end
          end
          readers.each(&:join)
          cmd.exit_status = wait_thr.value.to_i
          output.log_command_exit(cmd)
        end
      end
    end

    module NetsshBackend
      private

      def execute_command(cmd)
        secret = RegistryStdinLogin.stdin_for(cmd)
        return super unless secret

        output.log_command_start(cmd.with_redaction)
        cmd.started = true
        exit_status = nil
        with_ssh do |ssh|
          ssh.open_channel do |chan|
            # Deliberately no request_pty — see the header.
            chan.exec(cmd.to_command) do |ch, success|
              raise SSHKit::Command::Failed, "could not execute #{cmd.with_redaction} on #{host}" unless success

              ch.on_data do |c, data|
                cmd.on_stdout(c, data)
                output.log_command_data(cmd, :stdout, data)
              end
              ch.on_extended_data do |c, _type, data|
                cmd.on_stderr(c, data)
                output.log_command_data(cmd, :stderr, data)
              end
              ch.on_request("exit-status") { |_c, data| exit_status = data.read_long }
              ch.send_data(secret.reveal)
              ch.eof!
            end
            chan.wait
          end
          ssh.loop
        end
        if exit_status
          cmd.exit_status = exit_status
          output.log_command_exit(cmd)
        end
      end
    end

    def self.install!
      unless Kamal::VERSION == KAMAL_VERSION
        raise "KamalExt::RegistryStdinLogin was written for Kamal #{KAMAL_VERSION}, this is " \
              "#{Kamal::VERSION}: re-read Kamal::Commands::Registry#login, then update this file"
      end
      Kamal::Commands::Registry.prepend(RegistryCommand)
      SSHKit::Backend::Local.prepend(LocalBackend)
      SSHKit::Backend::Netssh.prepend(NetsshBackend)
    end
  end
end

KamalExt::RegistryStdinLogin.install!
