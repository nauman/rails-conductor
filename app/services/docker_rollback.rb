require "shellwords"

# Boots a previously-shipped docker release again (ADR 0003).
#
# This is possible only because the deploy path now tags images by commit SHA
# and retains them. Previously every build was `:latest` and the old image was
# pruned seconds later, so there was no artifact to return to — which is why
# docker apps "didn't support rollback". Nothing about it was hard; the release
# was simply being thrown away.
#
# No rebuild: the image already exists on the host, so this is stop → run the
# older tag → repoint the edge. That also makes it fast, which matters when
# you're rolling back because production is broken.
class DockerRollback
  attr_reader :app, :deployment, :error

  def initialize(app, deployment, ssh: nil)
    @app = app
    @deployment = deployment
    @ssh = ssh || SshConnection.new(app.server)
  end

  # `version` is the immutable image tag recorded on the target deployment.
  def rollback!(version)
    deployment.start!
    log "Rolling back #{app.name} to release #{version} (docker)"

    return fail_with("No release version to roll back to") if version.blank?
    return fail_with("App has no server") unless app.server

    deployment.mark_deploying!
    deployment.update!(release_version: version)

    return false unless image_present?(version)

    # Taken before anything is stopped: a route change that will not end is then a
    # rollback that did not start, not an app without a route.
    return false unless EdgeLock.hold(app, wait: AppDeployer::EDGE_WAIT) { move_to(version) }

    deployment.succeed!
    log "Rollback to #{version} completed"
    true
  rescue EdgeLock::Busy => e
    fail_with("#{e.message.upcase_first}. Nothing was stopped; try again in a minute.")
  rescue StandardError => e
    fail_with("Unexpected error: #{e.message}")
  end

  private

  def move_to(version)
    app.reread_domain
    return false unless domain_allowed?

    @previous_edge_upstream = current_edge_upstream
    return false unless swap_to(version)

    unless republish_edge(version)
      # The old container is already gone, so there is nothing to restore it to —
      # but leaving the edge pointing at a dead target is a silent outage. Say so
      # loudly rather than reporting a completed rollback.
      log "ERROR: the rolled-back container is running but the edge was NOT repointed. " \
          "Public traffic is DOWN until the route is fixed by hand " \
          "(previous upstream: #{@previous_edge_upstream || 'unknown'})."
      return false
    end

    true
  end

  # A domain that something else has would be refused after the container is gone, and with
  # that container goes the hostname that still works.
  def domain_allowed?
    return true if app.domain.blank? || app.server.edge_type != "kamal_proxy"

    Edge.for(app.server, ssh: @ssh).check!(domain: app.domain) do |route|
      @allowed_route = route
      DomainRoute.may_take?(app, route, ssh: @ssh)
    end
    true
  rescue Edge::KamalProxyAdapter::Error => e
    fail_with("#{e.message.upcase_first}#{"." unless e.message.end_with?(".")} Nothing was stopped, the running container is untouched.")
    false
  end

  # Fail before touching the running container: a rollback that stops the app and
  # THEN discovers the target image is gone has turned a bad release into an
  # outage.
  def image_present?(version)
    res = @ssh.execute_with_status("docker image inspect #{esc(ref(version))} >/dev/null 2>&1 && echo PRESENT")
    return true if res[:output].to_s.include?("PRESENT")

    fail_with("Image #{ref(version)} is not on #{app.server.name} — it may have aged out " \
              "of the retained releases (keeping #{AppDeployer::RETAINED_RELEASES}).")
    false
  end

  # The env file must be removed however this ends — a failed upload leaving a
  # partial file, an exception mid-swap, or an early return on a boot failure. Doing
  # it after run_command covered exactly one of those.
  def swap_to(version)
    swap_to!(version)
  ensure
    # REPORTING MUST NOT BECOME THE FAILURE. This runs in an ensure, so an exception
    # escaping here abandons the rest of the rollback — a successful container swap
    # would never reach republish_edge, leaving traffic pointed at a container that
    # no longer exists. Tidying up is not worth an outage.
    begin
      # A false return means the file is STILL THERE — credentials left on the host.
      # Ignoring it made a failed cleanup indistinguishable from a clean one.
      unless deploy_env.remove!(@ssh)
        log("WARNING: the environment file at #{deploy_env.file_path} could not be removed — " \
            "it holds this app's sensitive values and should be deleted by hand")
      end
    rescue StandardError => e
      begin
        log("WARNING: could not remove the environment file: #{e.message}")
      rescue StandardError
        Rails.logger.warn("[docker-rollback] could not remove #{deploy_env.file_path}") rescue nil
      end
    end
  end

  def swap_to!(version)
    # Stop whatever is ACTUALLY serving, resolved by label — after a
    # zero-downtime deploy the live container is app-<id>-r<rev>-<sha>, so
    # stopping the legacy fixed name would leave it running and roll back into a
    # split-traffic state.
    # BEFORE ANYTHING IS DESTROYED. An unsupported value or a failed upload found
    # after the live container is gone is an outage caused by a check we could have
    # run first.
    begin
      unless deploy_env.upload!(@ssh)
        fail_with("Could not write the environment file to #{app.server.name}: #{@ssh.error} — " \
                  "nothing was stopped, the running container is untouched")
        return false
      end
    rescue DeployEnv::Unsupported => e
      fail_with("#{e.message} Nothing was stopped — the running container is untouched.")
      return false
    end

    live = live_container
    if live.present?
      @ssh.execute_with_status("docker stop #{esc(live)} 2>/dev/null || true")
      @ssh.execute_with_status("docker rm #{esc(live)} 2>/dev/null || true")
    end
    @ssh.execute_with_status("docker stop #{esc(app.container_name)} 2>/dev/null || true")
    @ssh.execute_with_status("docker rm #{esc(app.container_name)} 2>/dev/null || true")

    res = @ssh.execute_with_status(run_command(version))
    if res[:success]
      # `docker run -d` succeeding means the daemon accepted it, not that the
      # process stayed up. Confirm before calling the rollback done.
      running = running_release(version)
      return true if running.present?

      fail_with(running ? "Rolled-back container #{ref(version)} exited immediately" :
                          "#{app.server.name} did not answer whether the rolled-back container #{ref(version)} is running")
      return false
    end

    fail_with("Failed to boot #{ref(version)}: #{res[:stderr].presence || res[:output]}")
    false
  end

  def run_command(version)
    runtime_port = app.runtime_port
    parts = [
      "docker run -d",
      "--name #{esc(app.container_name)}",
      "--restart unless-stopped",
      "--label service=#{esc(app.resource_key)}",
      "--label role=web",
      "--label destination=production",
      "--label conductor.infra_revision=#{app.infra_revision}",
      "--label conductor.release=#{esc(version)}"
    ] + app.host_port_flags
    parts << "--network #{esc(app.deploy_network)}" if app.deploy_network.present?
    parts += [ "-e PORT=#{runtime_port}", "-e RAILS_ENV=production", "-e RAILS_LOG_TO_STDOUT=true" ]
    (parts + [ deploy_env_flags, esc(ref(version)) ]).join(" ")
  end

  # A rollback replaces the container, so ANY edge that points at the old one
  # must follow — kamal-proxy by container id, Caddy by host:port. Skipping the
  # Caddy case left the edge on the container we just removed.
  def republish_edge(version)
    container = running_release(version)
    return fail_with("Rolled back container did not start — edge not repointed") if container.blank?

    # Without a domain too: one that is saved later is routed to the container on record.
    app.update!(container_id: container)
    return true if app.domain.blank?
    return true if app.server.edge_type.blank? || app.server.edge_type == "none"

    if app.server.edge_type == "kamal_proxy"
      Edge.for(app.server, ssh: @ssh).publish(domain: app.domain, upstream: "#{container}:#{app.runtime_port}",
                                              health_check_path: app.health_check_path) do |route|
        # What was allowed before the container went still is: gone, it is nobody's any more.
        route == @allowed_route || DomainRoute.may_take?(app, route, ssh: @ssh)
      end
    else
      # The rolled-back container binds the app's own port again, so Caddy points
      # back at the stable loopback address.
      Edge.for(app.server).publish(domain: app.domain, upstream: "127.0.0.1:#{app.published_port}")
    end
    true
  rescue StandardError => e
    fail_with("Edge republish failed after rollback: #{e.message}")
    false
  end

  # By release too, or a container that would not go away passes for the one that replaced it.
  # nil: the server did not say.
  def running_release(version)
    res = @ssh.execute_with_status(app.running_container_command(app.container_name, release: version))
    res[:output].to_s.strip if res[:success]
  end

  # Recorded before the swap so a failed repoint can name what the edge used to
  # point at — the operator needs that to fix it by hand.
  def current_edge_upstream
    return nil unless app.server.edge_type == "kamal_proxy"

    res = @ssh.execute_with_status("docker exec kamal-proxy kamal-proxy ls 2>/dev/null")
    res[:output].to_s.lines.find { |l| l.include?(app.domain.to_s) }&.strip
  end

  # What is serving now, by the stable service label (ADR 0003/0004).
  def live_container
    res = @ssh.execute_with_status(%(docker ps -q -f "label=service=#{esc(app.resource_key)}" | head -n1))
    res[:output].to_s.strip
  end

  def ref(version) = "#{app.image_name}:#{version}"
  def esc(str) = Shellwords.escape(str.to_s)

  # ONE PLACE, shared with the deploy path. This method used to be a second copy,
  # and the copies had drifted: the deploy path redacted secrets from its logs, this
  # one did not redact at all, so a rollback wrote every credential into the
  # deployment record in clear. Duplicated logic fails in whichever copy nobody reads.
  def deploy_env = @deploy_env ||= DeployEnv.new(app, server: app.server, deployment_id: deployment.id)

  def deploy_env_flags(redacted: false) = deploy_env.flags(redacted: redacted)

  def log(message)
    deployment.append_log(message)
    Rails.logger.info("[docker-rollback] #{message}")
  end

  def fail_with(message)
    @error = message
    log "ERROR: #{message}"
    deployment.fail!(message)
    false
  end
end
