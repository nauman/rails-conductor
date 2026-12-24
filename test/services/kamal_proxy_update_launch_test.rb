require "test_helper"

# The two commands Conductor runs over SSH before the update owns the host:
# the preflight (can the script outlive this session?) and the launch (did it
# actually start?). Both are run here, not read.
class KamalProxyUpdateLaunchTest < ActiveSupport::TestCase
  RUN = "20261225000000-abc123".freeze

  def with_env(vars)
    saved = vars.keys.to_h { |k| [ k, ENV[k] ] }
    vars.each { |k, v| ENV[k] = v }
    yield
  ensure
    saved.each { |k, v| ENV[k] = v }
  end

  def bin_with(dir, tools: %w[setsid nohup timeout flock curl docker], busctl: nil, free_kb: 999_999)
    bin = File.join(dir, "bin")
    FileUtils.mkdir_p(bin)
    tools.each { |t| File.write(File.join(bin, t), "#!/bin/sh\nexit 0\n") }
    File.write(File.join(bin, "df"), "#!/bin/sh\necho 'Filesystem 1K-blocks Used Available'\necho \"/dev/x 1 1 #{free_kb}\"\n")
    File.write(File.join(bin, "busctl"), "#!/bin/sh\necho '#{busctl}'\n") if busctl
    Dir[File.join(bin, "*")].each { |f| File.chmod(0o755, f) }
    %w[mkdir chmod awk cat grep sleep tail printf].each do |t|
      real = `command -v #{t}`.strip
      File.symlink(real, File.join(bin, t)) if real.present? && !File.exist?(File.join(bin, t))
    end
    bin
  end

  def prepare(dir, **opts)
    run_shell(KamalProxyUpdate.prepare_command, env: { "PATH" => bin_with(dir, **opts), "HOME" => dir })
  end

  test "preflight passes on an ordinary host and makes the private work dir" do
    in_a_sandbox do |dir|
      _out, err, code = prepare(dir, busctl: "b false")
      assert_equal 0, code, err
      assert_equal "700", format("%o", File.stat(File.join(dir, KamalProxyUpdate::WORK_DIR)).mode & 0o777)
    end
  end

  test "preflight refuses where logind would kill the script with the SSH session" do
    in_a_sandbox do |dir|
      _out, err, code = prepare(dir, busctl: "b true")
      assert_equal 1, code
      assert_match(/KillUserProcesses/, err)
    end
  end

  test "preflight refuses a host without timeout, and one without disk for the status" do
    in_a_sandbox do |dir|
      _out, err, code = prepare(dir, tools: %w[setsid nohup flock curl docker])
      assert_equal 1, code
      assert_match(/timeout is not installed/, err)
    end
    in_a_sandbox do |dir|
      _out, err, code = prepare(dir, free_kb: 100)
      assert_equal 1, code
      assert_match(/less than 10 MB/, err)
    end
  end

  def launch(dir, script_body)
    work = File.join(dir, KamalProxyUpdate::WORK_DIR)
    FileUtils.mkdir_p(work)
    File.write(File.join(work, "#{RUN}.sh"), script_body)
    bin = File.join(dir, "bin")
    FileUtils.mkdir_p(bin)
    # setsid is Linux-only; on the test machine stand in with a plain exec.
    File.write(File.join(bin, "setsid"), "#!/bin/sh\nexec \"$@\"\n")
    File.chmod(0o755, File.join(bin, "setsid"))
    path = "#{bin}:#{ENV['PATH']}"
    run_shell(KamalProxyUpdate.launch_command(RUN), env: { "PATH" => path, "HOME" => dir })
  end

  test "launch says started only once the script has reported its pid" do
    in_a_sandbox do |dir|
      out, err, code = launch(dir, "#!/bin/sh\nprintf 'pid=%s\\n' $$ >> \"$HOME/#{KamalProxyUpdate::WORK_DIR}/#{RUN}.status\"\n")
      assert_equal 0, code, err
      assert_match(/started/, out)
    end
  end

  test "launch fails when the script dies before reporting in" do
    in_a_sandbox do |dir|
      out, err, code = launch(dir, "#!/bin/sh\necho boom\nexit 1\n")
      assert_equal 1, code
      assert_no_match(/started/, out)
      assert_match(/did not report in/, err)
    end
  end

  test "launch refuses to start a run id that already exists" do
    in_a_sandbox do |dir|
      work = File.join(dir, KamalProxyUpdate::WORK_DIR)
      FileUtils.mkdir_p(work)
      File.write(File.join(work, "#{RUN}.status"), "phase=stopping\npid=1\n")
      _out, err, code = launch(dir, "#!/bin/sh\nexit 0\n")
      assert_equal 3, code
      assert_match(/already exists/, err)
      assert_match(/phase=stopping/, File.read(File.join(work, "#{RUN}.status")), "the earlier run's record must survive")
    end
  end

  LocalSsh = Struct.new(:error) do
    def execute_with_status(cmd)
      o, e, s = Open3.capture3("/bin/sh", "-c", cmd)
      { success: s.success?, stdout: o, stderr: e, exit_code: s.exitstatus }
    end
  end

  test "the latest-run status skips a refusal and shows the run that changed something" do
    in_a_sandbox do |dir|
      work = File.join(dir, KamalProxyUpdate::WORK_DIR)
      FileUtils.mkdir_p(work)
      older = File.join(work, "20261225000000-aaaaaa.status")
      newer = File.join(work, "20261225000100-bbbbbb.status")
      File.write(older, "pid=999999\nphase=starting\n")
      File.write(newer, "pid=1\nphase=queued\nresult=refused\ndetail=another proxy update holds the lock\n")
      File.utime(Time.now - 60, Time.now - 60, older)
      st = with_env("HOME" => dir) { KamalProxyUpdate.status(nil, ssh: LocalSsh.new(nil)) }
      assert st[:ok], st.inspect
      assert_equal "20261225000000-aaaaaa", st[:run_id]
      assert st[:urgent], "a dead run mid-swap behind a refusal must still read as urgent"
    end
  end

  test "launch refuses a run id that is not one" do
    assert_raises(ArgumentError) { KamalProxyUpdate.launch_command("x; rm -rf /") }
  end
end
