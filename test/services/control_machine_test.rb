require "test_helper"

# The command itself is what is tested, run against a `docker` that answers like the real one.
class ControlMachineTest < ActiveSupport::TestCase
  def builds?(script)
    in_a_sandbox(files: { "docker" => "#!/bin/sh\n#{script}\n" }) do |dir|
      FileUtils.chmod(0o755, "#{dir}/docker")
      shell = Object.new
      shell.define_singleton_method(:run) do |*command, **opts|
        LocalShell.new.run("/bin/sh", "-c", 'exec "$@"', "sh", *command, env: { "PATH" => "#{dir}:/usr/bin:/bin" }, **opts)
      end
      return ControlMachine.ask(shell: shell)
    end
  end

  test "a client that reaches a daemon can build, and one that does not cannot" do
    assert builds?('[ "$*" = "version --format {{.Server.Version}}" ] && echo 27.0')
    refute builds?("echo 'Cannot connect to the Docker daemon' >&2; exit 1")
  end

  test "the answer is remembered for a while, a no as well" do
    asked = 0
    ControlMachine.stub(:ask, -> { asked += 1; false }) do
      travel_to(1.year.from_now) { 2.times { refute ControlMachine.remembered_builds_images? } }
      travel_to(1.year.from_now + 2.minutes) { refute ControlMachine.remembered_builds_images? }
    end
    assert_equal 2, asked
  ensure
    ControlMachine.instance_variable_set(:@asked_at, nil)
  end

  test "no docker command at all is a no" do
    missing = Object.new
    missing.define_singleton_method(:run) { |*, **opts| LocalShell.new.run("/nonexistent/docker", **opts) }
    refute ControlMachine.ask(shell: missing)
  end
end
