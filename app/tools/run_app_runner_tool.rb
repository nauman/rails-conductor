# Run a one-off command inside an app's LIVE container over SSH — the
# non-interactive equivalent of `kamal console`. For Rails, `ruby` (arbitrary Ruby
# via `bin/rails runner -`) or `task` (a bare rails/rake task name); for any app,
# `command` (a program and its arguments, as a list). kamal + docker apps only —
# native apps have no container to exec into.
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

  # The audit log keeps Rails runs as they are. A `command` may have a secret in it that
  # Conductor does not know, and its output is the app's data: AppCommandRun is the record.
  def self.audit_arguments(args)
    args.key?("command") ? args.merge("command" => "[OMITTED]") : args
  end

  def self.audit_result(value)
    value.is_a?(Hash) && value.key?(:command_run_id) ? value.merge(ran: "[OMITTED]", output: "[OMITTED]") : value
  end

  def initialize(user:)
    @user = user
  end

  def call(input)
    if !input["command"].nil? && (refusal = command_refusal(input))
      return Result.fail(refusal)
    end

    app = find_app(input)
    return Result.fail("App not found: #{input['app_id'] || input['app_name']}") unless app
    return Result.fail("App '#{app.name}' has no server with SSH configured.") unless app.server&.ssh_configured?
    unless app.kamal? || app.docker?
      return Result.fail("Runner is for kamal or docker apps (#{app.name} is #{app.deploy_method}). " \
                         "Native apps have no container — use the systemd unit directly.")
    end

    return run_command(app, input["command"]) unless input["command"].nil?

    ruby = input["ruby"].to_s
    task = input["task"].to_s.strip
    if ruby.present? && task.present?
      return Result.fail("Pass either `ruby` or `task`, not both.")
    elsif ruby.blank? && task.blank?
      return Result.fail("Pass `ruby` (arbitrary Ruby, run via `rails runner`), `task` (a bare rails/rake task) or `command` (any program, as a list).")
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

  # Everything that can be refused without looking at the app.
  def command_refusal(input)
    if input["ruby"].present? || input["task"].present?
      return "Pass `command`, `ruby` or `task`, not more than one."
    end
    # A list of ids or names would become an IN query and pick one of them.
    return "app_id must be a single app id." if input["app_id"].present? && !input["app_id"].to_s.match?(/\A\d+\z/)
    return "app_name must be a text." unless input["app_name"].nil? || input["app_name"].is_a?(String)
    # An app's name is unique nowhere: a command must not go to whichever is found first.
    if input["app_id"].blank? && visible_apps.where(name: input["app_name"]).limit(2).count > 1
      return "More than one app is named #{input['app_name']}; pass app_id."
    end

    AppCommandRun.refusal(input["command"])
  end

  def run_command(app, argv)
    mask = AppSecretMask.for(app)
    organization = app.organization || app.server.organization
    record = AppCommandRun.create!(
      organization: organization, app: app, app_name: app.name, server: app.server, server_name: app.server.name,
      user: @user, command: mask.mask_parts(argv)
    )
    res = RemoteAppCommand.new(app, mask: mask).run(argv, timeout: DEADLINE)
    record.finish!(res.status, exit_code: res.exit_code)

    Result.ok({
      app:            app.name,
      deploy_method:  app.deploy_method,
      kind:           "command",
      ran:            record.command_line.truncate(400),
      ok:             res.ok?,
      status:         record.status,
      exit_code:      res.exit_code,
      no_container:   res.status == :no_container,
      timed_out:      res.status == :timed_out,
      output:         res.output,
      truncated:      res.truncated,
      command_run_id: record.id,
      message:        command_message(app, res),
      _organization:  organization
    })
  rescue StandardError => e
    # The message goes to the caller, the MCP log and the chat, and may quote the command.
    doubt = record ? "Conductor failed while it ran the command, which may have run. Check its effect before trying again." : "Nothing ran."
    Result.fail("#{doubt} #{mask&.mask(e.message)}".strip)
  ensure
    # Changed but not saved: the result came and could not be written down.
    record.lost! if record && (record.status == "running" || record.changed?)
  end

  def command_message(app, res)
    case res.status
    when :succeeded then "Ran the command in #{app.name}'s container (exit 0)."
    when :failed
      hint = " The program may not exist in the image." if [ 126, 127 ].include?(res.exit_code)
      "The command in #{app.name} ended with exit #{res.exit_code}; see output.#{hint}"
    when :timed_out
      "Conductor stopped waiting after #{DEADLINE}s. The command was not stopped and may still be running " \
        "in #{app.name}'s container, and some of its output may be missing. Check its effect before trying again."
    when :no_container
      "No running container of #{app.name}'s current setup was found, so nothing ran. Conductor looks for the label " \
        "#{RemoteAppCommand.service_names(app).map { |name| "service=#{name}" }.join(' or ')}."
    when :ambiguous, :not_started then "Nothing ran. #{res.error}"
    else
      "Conductor sent the command and did not learn how it ended. It may have run. Check its effect before trying again. #{res.error}"
    end
  end

  def truncate(str)
    return str if str.length <= MAX_OUTPUT
    "#{str[0, MAX_OUTPUT]}\n… (truncated #{str.length - MAX_OUTPUT} more chars)"
  end
end
