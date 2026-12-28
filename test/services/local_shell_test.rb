require "test_helper"

class LocalShellTest < ActiveSupport::TestCase
  test "runs a command, streams output lines, and reports success" do
    lines = []
    result = LocalShell.new.run("bash", "-lc", "echo one; echo two") { |l| lines << l }

    assert result.success?
    assert_equal 0, result.exit_code
    assert_equal %w[one two], lines
    assert_includes result.output, "one"
  end

  test "reports failure with the exit code" do
    result = LocalShell.new.run("bash", "-lc", "exit 3")
    refute result.success?
    assert_equal 3, result.exit_code
  end

  # docker build output can carry raw binary bytes; a single unscrubbed line
  # poisons the accumulated log and Postgres rejects it on append_log.
  test "output with invalid UTF-8 bytes is scrubbed, accumulated, and yielded as valid UTF-8" do
    lines = []
    result = LocalShell.new.run("bash", "-lc", %q(printf 'ok\n\xff\xfe bad\n')) { |l| lines << l }

    assert result.success?
    assert result.output.valid_encoding?, "accumulated output must be valid UTF-8"
    assert_equal Encoding::UTF_8, result.output.encoding
    assert lines.all?(&:valid_encoding?), "yielded lines must be valid UTF-8"
    assert_includes lines, "ok"
    assert_nothing_raised { "prefix #{result.output}" }
  end

  test "runs in the given directory with the given env" do
    Dir.mktmpdir do |dir|
      out = []
      LocalShell.new.run("bash", "-lc", "pwd; echo $FOO", chdir: dir, env: { "FOO" => "bar" }) { |l| out << l }
      assert_includes out.join("\n"), File.realpath(dir)
      assert_includes out, "bar"
    end
  end

  # The kamal runner path runs inside an HTTP request. Without a deadline a slow
  # `kamal app exec` holds a request slot past the proxy's budget, and the proxy
  # answers with an HTML page instead of the tool's JSON.
  test "a timeout stops the command, kills its whole process group, and keeps the output so far" do
    Dir.mktmpdir do |dir|
      pidfile = File.join(dir, "grandchild.pid")
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      result = LocalShell.new.run("sh", "-c", "echo started; sleep 30 & echo $! > #{pidfile}; wait", timeout: 0.5)

      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
      assert result.timed_out?
      refute result.success?
      assert_includes result.output, "started"

      grandchild = Integer(File.read(pidfile))
      alive = begin
        Process.kill(0, grandchild)
        true
      rescue Errno::ESRCH
        false
      end
      refute alive, "the grandchild (kamal's ssh, here `sleep`) must not outlive the deadline"
    end
  end

  test "a command that finishes inside its timeout is a normal result" do
    lines = []
    result = LocalShell.new.run("sh", "-c", "echo one; printf two", timeout: 10) { |l| lines << l }

    assert result.success?
    refute result.timed_out?
    assert_equal %w[one two], lines, "a last line with no newline still arrives"
  end

  test "the deadline holds after the command closes its output — EOF is not exit" do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    result = LocalShell.new.run("sh", "-c", "exec 1>&- 2>&-; sleep 30", timeout: 0.3)

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
    assert result.timed_out?
  end

  test "a command that exited while its child held the output open keeps its result" do
    result = LocalShell.new.run("sh", "-c", "echo done; sleep 30 & exit 3", timeout: 0.5)

    refute result.timed_out?, "the command finished — reporting a timeout invites a blind retry"
    assert_equal 3, result.exit_code
    assert_equal "done\n", result.output
  end
end
