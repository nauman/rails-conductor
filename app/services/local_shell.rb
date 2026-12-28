require "open3"

# Runs a command as a local subprocess (in Conductor's own container), streaming
# combined stdout/stderr line-by-line to a block. Used by KamalDeployer now that
# Conductor is the Kamal *control machine* (it runs `kamal` locally rather than
# over SSH on the target). Injectable so deployers can be unit-tested.
class LocalShell
  Result = Struct.new(:success, :exit_code, :output, :timed_out, keyword_init: true) do
    def success? = success
    def timed_out? = !!timed_out
  end

  # command: array form preferred (no shell parsing), e.g. ["git", "fetch"].
  # chdir/env optional. Yields each output line (chomped) as it arrives.
  #
  # timeout: (seconds) bounds the run. On expiry the command's whole process group
  # is killed — kamal's ssh child included — and the Result is timed_out with the
  # output so far. Killing the LOCAL ssh does not reach a process it started on a
  # remote host; that may still be running.
  def run(*command, chdir: nil, env: {}, timeout: nil, &block)
    return run_with_deadline(command, chdir:, env:, timeout:, &block) if timeout

    opts = {}
    opts[:chdir] = chdir if chdir
    output = +""
    status = nil

    Open3.popen2e(stringify(env), *command, opts) do |_stdin, out, wait_thr|
      # Scrub at the point of accumulation, same as SshConnection: build tools
      # (docker especially) emit raw binary bytes, and one unscrubbed line makes
      # the whole log invalid UTF-8 — Postgres then rejects the append_log write.
      out.binmode
      out.each_line do |line|
        line = SshConnection.utf8(line)
        output << line
        yield line.chomp if block_given?
      end
      status = wait_thr.value
    end

    Result.new(success: status.success?, exit_code: status.exitstatus, output: output)
  rescue StandardError => e
    Result.new(success: false, exit_code: -1, output: e.message)
  end

  KILL_GRACE = 2

  private

  # Same contract as #run, read with IO.select against a deadline instead of a
  # blocking each_line. The command leads its own process group so one signal
  # reaches everything it spawned.
  def run_with_deadline(command, chdir:, env:, timeout:)
    opts = { pgroup: true }
    opts[:chdir] = chdir if chdir
    output = +""
    pending = +""
    timed_out = false
    deadline = monotonic_now + timeout

    Open3.popen2e(stringify(env), *command, opts) do |_stdin, out, wait_thr|
      out.binmode
      emit = lambda do |line|
        line = SshConnection.utf8(line)
        output << line
        yield line.chomp if block_given?
      end

      loop do
        remaining = deadline - monotonic_now
        if remaining <= 0
          timed_out = true
          break
        end
        next unless IO.select([ out ], nil, nil, remaining)

        chunk = out.read_nonblock(4096, exception: false)
        break if chunk.nil? # EOF
        next if chunk == :wait_readable

        pending << chunk
        while (nl = pending.index("\n"))
          emit.call(pending.slice!(0..nl))
        end
      end
      emit.call(pending) unless pending.empty?
      # EOF is not exit: a command can close its output and keep running. Nor is
      # the deadline: it can exit while a child it left behind holds the output
      # open. That is a result, not a timeout; the leftovers still go.
      unfinished = wait_thr.join([ deadline - monotonic_now, 0 ].max).nil?
      kill_group(wait_thr.pid) if timed_out || unfinished

      if unfinished
        wait_thr.join
        return Result.new(success: false, exit_code: nil, output: output, timed_out: true)
      end

      status = wait_thr.value
      Result.new(success: status.success?, exit_code: status.exitstatus, output: output)
    end
  rescue StandardError => e
    Result.new(success: false, exit_code: -1, output: e.message)
  end

  def kill_group(pgid)
    Process.kill("TERM", -pgid)
    deadline = monotonic_now + KILL_GRACE
    sleep 0.05 while group_alive?(pgid) && monotonic_now < deadline
    Process.kill("KILL", -pgid) if group_alive?(pgid)
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end

  # EPERM, not ESRCH, is what macOS returns once only zombies are left in the
  # group — gone for our purposes, since we own every process in it.
  def group_alive?(pgid)
    Process.kill(0, -pgid)
    true
  rescue Errno::ESRCH, Errno::EPERM
    false
  end

  def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def stringify(env)
    env.transform_keys(&:to_s).transform_values { |v| v.nil? ? nil : v.to_s }
  end
end
