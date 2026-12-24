# conductor_server actions for a server's kamal-proxy:
#
#   proxy_inspect        read-only: container, image, ports, volumes, networks,
#                        run command, routes. Changes nothing.
#   proxy_update         report-first: a bare call prints the plan; confirm:true
#                        starts the host-side update (KamalProxyUpdate).
#   proxy_update_status  the outcome, read from the host's status file.
#
# The update returns before the proxy stops. When Conductor itself sits behind
# that proxy the caller's connection would otherwise be the first casualty; the
# status action is how the caller finds out what happened.
module KamalProxyTools
  module Common
    include ActorScoped

    def initialize(user:)
      @user = user
    end

    private

    def server_from(input)
      server = find_server(input)
      return [ nil, "Server not found: #{input['server_id'] || input['server_name']}" ] unless server
      return [ nil, "SSH is not configured for #{server.name}" ] unless server.ssh_configured?

      [ server, nil ]
    end

    def inspect_server(server)
      result = KamalProxyInspection.new(server).call
      return [ nil, "Could not inspect kamal-proxy on #{server.name}: #{result.error}" ] unless result.ok?

      [ result, nil ]
    end

    def apps_behind(server)
      server.apps.where.not(domain: [ nil, "" ]).order(:name).pluck(:name, :domain).map { |n, d| "#{n} (#{d})" }
    end
  end

  class Inspect
    include Common

    def call(input)
      server, err = server_from(input)
      return Result.fail(err) if err

      inspection, err = inspect_server(server)
      return Result.fail(err) if err

      Result.ok(inspection.report.merge(server: server.name, _organization: server.organization))
    end
  end

  class Update
    include Common

    def call(input)
      server, err = server_from(input)
      return Result.fail(err) if err

      version = input["version"].to_s.strip
      return Result.fail("version is required, e.g. v0.10.5") if version.empty?
      unless version.match?(KamalProxyUpdate::VERSION_FORMAT)
        return Result.ok(server: server.name, status: "refused", refusals: [ "version must look like v0.10.5" ],
                         _organization: server.organization)
      end

      idle, idle_err = idle_timeout_from(input["idle_timeout"])
      if idle_err
        return Result.ok(server: server.name, status: "refused", refusals: [ idle_err ], _organization: server.organization)
      end

      inspection, err = inspect_server(server)
      return Result.fail(err) if err

      update = KamalProxyUpdate.new(server, inspection, idle_timeout: idle)
      refusals = update.refusals(version)
      refusals << "a deployment is in progress on #{server.name}; wait for it to finish" if deploying?(server)
      if input["confirm"] == true && refusals.empty? && (busy = unfinished_run(server))
        refusals << "proxy update #{busy} on #{server.name} has not finished; read proxy_update_status first"
      end
      plan = update.plan(version)
      report = plan_report(server, inspection, update, plan, version, idle)

      return Result.ok(report.merge(status: "refused", refusals: refusals)) if refusals.any?
      return Result.ok(report.merge(status: "plan", next_step: "Re-run with confirm:true to start it.")) unless input["confirm"] == true

      state, detail = update.start!(plan)
      return Result.fail("Did not start the update on #{server.name}: #{detail}. Nothing was changed.") if state == :not_started

      if state == :uncertain
        return Result.ok(report.merge(
          status: "uncertain",
          run_id: plan.run_id,
          detail: detail,
          next_step: "The launch was sent but not confirmed, so the update MAY be running. Read " \
                     "conductor_server action=proxy_update_status server_id=#{server.id} run_id=#{plan.run_id} " \
                     "before anything else, and do not start another."
        ))
      end

      Result.ok(report.merge(
        status: "started",
        run_id: plan.run_id,
        next_step: "conductor_server action=proxy_update_status server_id=#{server.id} run_id=#{plan.run_id} " \
                   "— the update runs on the host by itself. If Conductor is behind this proxy, this " \
                   "connection may drop for a moment; read the status once Conductor answers again."
      ))
    end

    private

    # A whole number of seconds, given as a number or digits; nil when absent.
    def idle_timeout_from(raw)
      return [ nil, nil ] if raw.nil?

      seconds = case raw
      when Integer then raw
      when String then raw.strip.match?(/\A\d{1,5}\z/) ? raw.strip.to_i : nil
      end
      range = KamalProxyUpdate::IDLE_TIMEOUT_RANGE
      return [ seconds, nil ] if seconds && range.cover?(seconds)

      [ nil, "idle_timeout must be a whole number of seconds from #{range.min} to #{range.max}, e.g. 905" ]
    end

    # The latest non-refused run, if it has no result yet (running, or dead).
    def unfinished_run(server)
      st = KamalProxyUpdate.status(server)
      # No run ever, or none but refusals: nothing to wait for. Any other
      # failure to read means we do not know, and do not start.
      return nil if !st[:ok] && st[:error].to_s.match?(/no proxy update has run|no such proxy update run/)
      return "(status unreadable: #{st[:error]})" unless st[:ok]
      return nil if st[:finished] || st[:meaning].to_s.start_with?("The script never started")

      st[:run_id]
    end

    def deploying?(server)
      Deployment.in_progress.joins(:app).where(apps: { server_id: server.id }).exists?
    end

    def plan_report(server, inspection, update, plan, version, idle = nil)
      spec = inspection.spec
      report = {
        server: server.name,
        from: spec.summary[:image],
        to: plan.target,
        container: spec.summary.except(:unsupported, :reproducible),
        routes: inspection.routes.map(&:to_h),
        hosts_checked: plan.checks.map { |h, s| "#{s}://#{h}" },
        apps_with_domains_on_server: apps_behind(server),
        steps: [
          "wait #{KamalProxyUpdate::START_DELAY}s so this response can leave first",
          "record which hosts answer now",
          "pull #{plan.target} and check it accepts the run command (#{update.new_cmd.join(' ')}) — nothing is stopped if either fails",
          "stop #{spec.name} (#{KamalProxyUpdate::STOP_GRACE}s drain) and rename it, keeping it for the way back",
          "create #{spec.name} from #{plan.target} with the same config volume, ports, networks and options" \
            "#{idle ? ", and --idle-timeout=#{idle}s" : ''}",
          "within #{KamalProxyUpdate::VERIFY_SECONDS}s: every route listed again and every host that answered before answers again",
          "otherwise remove the new container, start the old one unchanged and verify it (#{KamalProxyUpdate::ROLLBACK_SECONDS}s)"
        ],
        create_command: spec.create_command(plan.target, cmd: update.new_cmd),
        expected_interruption: "about a second for every host on #{server.name} while the container is swapped",
        _organization: server.organization
      }
      report[:idle_timeout] = idle_report(spec, update, plan, idle) if idle
      report
    end

    def idle_report(spec, update, plan, idle)
      kamal = update.kamal_run_command
      {
        new_container: "#{idle}s (kamal-proxy's default is 60s; v0.9.0 had none)",
        old_container: "unchanged: on the way back it starts with its own run command (#{spec.cmd.join(' ')})",
        checked_before_stop: "#{plan.target} must accept `#{update.new_cmd.join(' ')} --help`, or nothing is stopped",
        how_long_it_lasts: [
          "kamal deploy (2.10.1) starts the existing container, so the setting stays.",
          (if kamal
             "kamal proxy reboot without a proxy.run section in deploy.yml reads ~/.kamal/proxy/image_version and " \
               "run_command; on success both are written (#{plan.target.split(':').last}, `#{kamal}`), so a reboot keeps " \
               "the version and the setting. If ~/.kamal/proxy does not exist nothing is written and the status says kamal_files=absent."
           else
             "the run command has characters Kamal's run_command file cannot carry, so it is not written: a kamal proxy reboot drops the setting."
           end),
          "kamal proxy reboot from an app whose deploy.yml has a proxy.run section uses that section instead; Kamal 2.10.1 " \
            "has no idle timeout there, so that reboot drops the setting.",
          "kamal proxy boot_config set or reset removes the run_command file, so a reboot after it drops the setting."
        ]
      }
    end
  end

  class Status
    include Common

    def call(input)
      server, err = server_from(input)
      return Result.fail(err) if err

      run_id = input["run_id"].presence
      if run_id && !run_id.to_s.match?(KamalProxyUpdate::RUN_ID_FORMAT)
        return Result.fail("run_id looks like 20261225093000-a1b2c3")
      end

      status = KamalProxyUpdate.status(server, run_id: run_id)
      return Result.fail("Could not read the proxy update status on #{server.name}: #{status[:error]}") unless status[:ok]

      Result.ok(status.except(:ok).merge(server: server.name, _organization: server.organization))
    end
  end
end
