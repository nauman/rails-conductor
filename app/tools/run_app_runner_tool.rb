# Run a one-off Rails command inside an app's LIVE container over SSH — the
# non-interactive equivalent of `kamal console`. Either `ruby` (arbitrary Ruby
# via `bin/rails runner -`) or `task` (a bare rails/rake task name). kamal +
# docker apps only — native apps have no container to exec into.
#
# Sensitive: it runs real code against the running production app. A mutating
# script is destructive — confirm with the user first (the skill enforces this).
class RunAppRunnerTool
  include ActorScoped

  MAX_OUTPUT = 16_000
  # A bare rails/rake task: letters, digits, underscore, colon (namespaces). No
  # shell metacharacters — the task is interpolated straight into the command.
  TASK_RE = /\A[a-z0-9_][a-z0-9_:]*\z/i
  # How long the runner waits before answering anyway. It must end INSIDE the
  # proxy's response_timeout (120s, config/deploy.yml), leaving room for the SSH
  # connect and the reply: past that budget the proxy, not Rails, writes the
  # response — an HTML 502/504 page in place of this tool's JSON.
  DEADLINE = 100

  def initialize(user:)
    @user = user
  end

  def call(input)
    app = find_app(input)
    return Result.fail("App not found: #{input['app_id'] || input['app_name']}") unless app
    return Result.fail("App '#{app.name}' has no server with SSH configured.") unless app.server&.ssh_configured?
    unless app.kamal? || app.docker?
      return Result.fail("Runner is for kamal or docker apps (#{app.name} is #{app.deploy_method}). " \
                         "Native apps have no container — use the systemd unit directly.")
    end

    ruby = input["ruby"].to_s
    task = input["task"].to_s.strip
    if ruby.present? && task.present?
      return Result.fail("Pass either `ruby` or `task`, not both.")
    elsif ruby.blank? && task.blank?
      return Result.fail("Pass `ruby` (arbitrary Ruby, run via `rails runner`) or `task` (a bare rails/rake task).")
    end
    if task.present? && !task.match?(TASK_RE)
      return Result.fail("Invalid task '#{task}'. Give a bare rails/rake task name (e.g. db:migrate:status) — no arguments or shell.")
    end

    runner = RemoteRailsRunner.new(app)
    kind, ran = task.present? ? [ "task", task ] : [ "ruby", ruby ]
    res = task.present? ? runner.run_task(task, timeout: DEADLINE) : runner.run(ruby, timeout: DEADLINE)

    output = res.output.to_s
    timed_out = res.timed_out?
    no_container = !timed_out && (res.exit_code == 3 || output.include?("NO_CONTAINER"))

    message =
      if timed_out
        "Conductor stopped waiting after #{DEADLINE}s. The #{kind} was not killed and may still be running " \
          "in #{app.name}'s container — check its effect before retrying anything that writes."
      elsif no_container
        "No running container found for #{app.name} — is it deployed and up? (sync_status to check)"
      elsif res.ok?
        "Ran #{kind} in #{app.name}'s container (exit #{res.exit_code})."
      else
        "#{kind} in #{app.name} exited #{res.exit_code || '?'} — see output."
      end

    Result.ok({
      app:           app.name,
      deploy_method: app.deploy_method,
      kind:          kind,
      ran:           ran.to_s[0, 400],
      ok:            res.ok? && !no_container && !timed_out,
      exit_code:     res.exit_code,
      no_container:  no_container,
      timed_out:     timed_out,
      output:        truncate(output),
      message:       message,
      _organization: app.organization || app.server&.organization
    })
  end

  private

  def truncate(str)
    return str if str.length <= MAX_OUTPUT
    "#{str[0, MAX_OUTPUT]}\n… (truncated #{str.length - MAX_OUTPUT} more chars)"
  end
end
