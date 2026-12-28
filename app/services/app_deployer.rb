require "shellwords"
require "base64"

class AppDeployer
  # IMPORTANT: this deployer is selected for non-Kamal deploy methods. A Kamal
  # app on a Caddy server is deployed by KamalDeployer, even though its edge is
  # Caddy. Do not put the fleet's Kamal+Caddy cutover guarantee here alone;
  # changes for that shape belong in KamalDeployer's fixed-port path too.
  attr_reader :app, :deployment, :ssh, :error

  def initialize(app, deployment)
    @app = app
    @deployment = deployment
    @ssh = SshConnection.new(app.server)
  end

  # Start the candidate alongside the old container, prove it healthy, swap the
  # edge, and only then drain. Possible ONLY when something can redirect traffic
  # AND the candidate can run without contending for the old container's host
  # port — which is exactly the kamal-proxy case: the proxy targets
  # container:port over the docker network, so the candidate needs no host port
  # at all. See ADR 0003 for why Caddy needs a port dance and an unproxied app
  # cannot have this at all.
  ZERO_DOWNTIME_STEPS = %i[
    ensure_docker prepare_repository_access clone_or_pull_repo build_image
    upload_env_file run_gated_migrations start_candidate health_check_candidate run_seeds_if_requested
    promote_candidate republish_edge_route drain_previous_container cleanup
  ].freeze

  # The original order. Traffic is down from stop_old_container until the edge is
  # republished — unavoidable when the fixed host port IS the service.
  STOP_FIRST_STEPS = %i[
    ensure_docker prepare_repository_access clone_or_pull_repo build_image
    upload_env_file run_gated_migrations stop_old_container start_container health_check
    run_seeds_if_requested republish_edge_route cleanup
  ].freeze

  # What a published image has no use for; `pull_image` takes their place.
  FROM_A_REPOSITORY = %i[prepare_repository_access clone_or_pull_repo build_image].freeze

  def deploy!
    deployment.start!
    log "Starting deployment for #{app.name}"

    unless app.server&.ssh_configured?
      return fail_with("Server SSH not configured")
    end

    steps = zero_downtime_cutover? ? ZERO_DOWNTIME_STEPS : STOP_FIRST_STEPS
    steps = steps.flat_map { |step| FROM_A_REPOSITORY.include?(step) ? (step == :build_image ? [ :pull_image ] : []) : [ step ] } if app.source_image.present?
    log(zero_downtime_cutover? ? "Cutover: candidate → health → swap → drain (no downtime)"
                               : "Cutover: stop-first (this app's shape cannot avoid a brief outage)")

    steps.each do |step|
      log "Running: #{step.to_s.humanize}"
      next if send(step)

      # A step that said why has already failed the deploy with that reason.
      return @error ? false : fail_with("Step failed: #{step}")
    end

    # Record the EXACT tag that shipped. Deployment.rollbackable requires it, so
    # without this a docker deploy could never appear as a rollback target — the
    # rollback engine existed but nothing could reach it. It must be the tag we
    # actually built, not the full SHA, or the rollback inspects an image that
    # does not exist.
    deployment.update!(release_version: release_tag)
    deployment.succeed!
    log "Deployment completed successfully (release #{release_tag})"
    broadcast_status("succeeded")
    true
  rescue => e
    fail_with("Unexpected error: #{e.message}")
  ensure
    # Two cleanups side by side means the first one raising skips the second — and
    # the first reads the app's env, so an env failure would strand the repository
    # key.
    #
    # The guarantee is actually held by report_cleanup_failure, which rescues its own
    # logging: `log` persists and broadcasts, and both can fail exactly when a deploy
    # is already going wrong. The enclosing `ensure` is a second line of defence for
    # the day someone adds a cleanup step that raises outside that helper — verified
    # by mutation: the behaviour test still passes without it, so it is belt and
    # braces rather than the mechanism.
    begin
      begin
        report_cleanup_failure("environment file") unless remove_env_file!
      rescue StandardError => e
        report_cleanup_failure("environment file", e)
      end
    ensure
      begin
        cleanup_repository_access
      rescue StandardError => e
        report_cleanup_failure("repository key", e)
      end
    end
  end

  private

  def log(message)
    deployment.append_log(message)
    broadcast(message)
    Rails.logger.info "[Deploy:#{app.slug}] #{message}"
  end

  def broadcast(message)
    timestamp = Time.current.strftime("%H:%M:%S")
    ActionCable.server.broadcast(
      "deployment_#{deployment.id}",
      { type: "log", line: "[#{timestamp}] #{ControlPlaneRedactor.redact(message, app.organization)}\n", status: deployment.status }
    )
  end

  # `display` is what gets logged/broadcast — pass a redacted variant for any
  # command that embeds secrets, so decrypted values never reach the log.
  # Decide success from the command's EXIT STATUS, not from whether it wrote to
  # stderr. git writes normal progress ("Cloning into '…'") to stderr even on
  # exit 0, so the old exec!-based path could neither see a real failure nor
  # trust a real success — execute_with_status captures the exit code and keeps
  # stderr as log output.
  def run(command, display: command) = run_for_result(command, display: display)[:success] ? true : false

  def run_for_result(command, display: command)
    log "> #{display}"
    result = ssh.execute_with_status(command)
    if result[:success]
      log result[:output] if result[:output].present?
    else
      log "FAILED (exit #{result[:exit_code] || "unknown"}): #{result[:stderr].presence || result[:output]}"
    end
    result
  end

  # For a command that can take many minutes: its output reaches the log while it runs.
  # In batches, because each line appended rewrites the whole stored log.
  STREAM_EVERY = 3 # seconds

  def run_streamed(command)
    log "> #{command}"
    pending = +""
    flushed_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = ssh.execute_stream(command) do |_stream, data|
      pending << data
      yield data if block_given?
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      next if now - flushed_at < STREAM_EVERY || !pending.include?("\n")

      whole, _, pending = pending.rpartition("\n")
      log whole
      flushed_at = now
    end
    log pending.chomp if pending.present?
    return true if result && result[:success]

    log "FAILED (#{result && result[:exit_code] ? "exit #{result[:exit_code]}" : ssh.error})"
    false
  end

  def fail_with(message)
    @error = message
    deployment.fail!(message)
    broadcast_status("failed")
    false
  end

  def broadcast_status(status)
    ActionCable.server.broadcast(
      "deployment_#{deployment.id}",
      { type: "status", status: status }
    )
  end

  def app_dir
    app.app_dir
  end

  # Docker, usable by the user Conductor logs in as, and the network the app's
  # container joins. PrepareServer sets all of it up; this is the last look before
  # a build that would otherwise fail minutes later with Docker's own words.
  def ensure_docker
    ready = run("command -v docker >/dev/null || (curl -fsSL https://get.docker.com | sh)") && run("docker info >/dev/null")
    unless ready
      fail_with("#{app.server.ssh_user_or_default} cannot use Docker on #{app.server.name}. Open the server's page and use Prepare this server.")
      return false
    end
    return true unless app.deploy_network == PrepareServer::NETWORK

    run("docker network inspect #{PrepareServer::NETWORK} >/dev/null 2>&1 || docker network create #{PrepareServer::NETWORK}")
  end

  # Private repositories use the app's existing read-only deploy key. Materialize
  # it only on the target host, with restrictive permissions, and redact the key
  # bytes from every deployment log/broadcast. Public repositories need no setup.
  def prepare_repository_access
    key = app.deploy_key&.private_key
    return true if key.blank?

    @repository_key_path = "/home/#{app.server.ssh_user_or_default}/.conductor/keys/#{app.resource_key}"
    key_dir = File.dirname(@repository_key_path)

    # UPLOADED, NOT ECHOED. This used to base64 the private key into the SSH command
    # string. Base64 is reversible, so the key sat in the remote process's argv for
    # the life of that command — readable in the host process table and by anything
    # recording commands. Redacting the LOGGED copy did nothing about that; it only
    # hid it from us.
    #
    # The directory is created first and separately, so no command ever carries the
    # material, and scp applies 0600 at creation rather than in a later chmod.
    return false unless run("mkdir -p #{esc(key_dir)} && chmod 700 #{esc(key_dir)}",
                            display: "preparing #{key_dir} for the repository key")

    if ssh.upload_content(key, @repository_key_path, mode: 0o600)
      log "Repository deploy key placed at #{@repository_key_path}"
      true
    else
      fail_with("could not place the repository deploy key on #{app.server.name}: #{ssh.error}")
      false
    end
  end

  def clone_or_pull_repo
    return false unless run("mkdir -p #{esc(app_dir)}")

    # Deploy the exact commit recorded on the deployment when one was given (e.g.
    # a webhook's `after` sha) so the audit trail matches what actually shipped —
    # not whatever HEAD happens to be. Fall back to the branch tip otherwise.
    target = deployment.commit_sha.presence

    # Probe existence with a command that always exits 0 (a missing checkout is
    # not a failure), then branch on the output.
    # Files that are not a checkout were put there by somebody. A probe that did not
    # answer says nothing about what is there, and a folder that cannot be listed is not
    # an empty one.
    return false unless run(%(if test -d #{esc(app_dir)}/.git; then echo exists; elif entries=$(ls -A #{esc(app_dir)}) && [ -z "$entries" ]; then echo missing; else echo occupied; fi))

    ok =
      if ssh.output.to_s.include?("exists")
        # The branch setting may name a tag, which `git clone --branch` accepts too. It
        # has no origin/<name>, and it can have moved since the last deploy, or be gone:
        # without pruning, a name deleted there would go on deploying from the copy here.
        reset = if target
          "git reset --hard #{esc(target)}"
        else
          names = [ "refs/remotes/origin/#{app.branch}", "refs/tags/#{app.branch}" ]
          lookups = names.map { |name| "git rev-parse -q --verify #{esc("#{name}^{commit}")}" }.join(" || ")
          "commit=$(#{lookups}) && git reset --hard \"$commit\""
        end
        set_repository_origin && run("cd #{esc(app_dir)} && #{git_prefix}git fetch --prune --prune-tags --tags --force origin && #{reset}")
      elsif ssh.output.to_s.include?("occupied")
        return fail_with("#{app_dir} on #{app.server.name} has files in it, or cannot be read, and is not a checkout Conductor made. " \
                         "Nothing was changed: move that folder away, then deploy again.")
      else
        # Return the CLONE's real result — never leak the `nil` from a trailing
        # `... if commit_sha.present?` on a first deploy (commit_sha is null then),
        # which is what falsely failed the step even though the clone succeeded.
        # Nothing is removed to make room: git takes an empty folder and refuses any other.
        run("#{git_prefix}git clone --branch #{esc(app.branch)} #{esc(repository_url)} #{esc(app_dir)}") &&
          (deployment.commit_sha.present? ? run("cd #{esc(app_dir)} && git reset --hard #{esc(target)}") : true)
      end

    record_shipped_sha if ok
    ok
  end

  def repository_url
    @repository_key_path ? DeployKey.ssh_url(app.repository_url) : app.repository_url
  end

  # The checkout keeps the address it was cloned from. Without this, an app given
  # another repository goes on deploying the old one, and says it succeeded.
  def set_repository_origin
    run("cd #{esc(app_dir)} && git remote set-url origin #{esc(repository_url)}", display: "pointing the checkout at the app's repository")
  end

  def git_prefix
    return "" unless @repository_key_path

    ssh_command = "ssh -i #{@repository_key_path} -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new"
    "GIT_SSH_COMMAND=#{esc(ssh_command)} "
  end

  def cleanup_repository_access
    return if @repository_key_path.blank?

    ssh.execute_with_status("rm -f #{esc(@repository_key_path)}")
  rescue StandardError => e
    log "WARNING: could not remove temporary repository key: #{e.message}"
  ensure
    @repository_key_path = nil
  end

  # Record what actually shipped, so a docker deploy's audit row carries the sha
  # (the kamal path already does this; the docker path recorded commit_sha: null).
  def record_shipped_sha
    return if deployment.commit_sha.present?

    run("cd #{esc(app_dir)} && git rev-parse HEAD")
    sha = ssh.output.to_s[/\b[0-9a-f]{40}\b/]
    deployment.update!(commit_sha: sha) if sha
  end

  # ADR 0003 — the artifact contract. Tag by commit SHA, not just :latest.
  # An immutable tag is what makes a release a THING that can be rolled back to;
  # `:latest` alone means every build destroys its predecessor's identity, which
  # is the entire reason docker apps had no rollback. :latest is kept alongside
  # as a convenience pointer for anything that still expects it.
  # The docker path builds ON THE TARGET — `run` is SSH to the app's own server —
  # so this build competes with whatever that box is already serving. Record it as
  # the fact it is; a status read that says "control machine" for these is wrong.
  def record_target_build
    host = "target-server:#{app.server&.ip_address}"
    app.update_columns(build_host: host) if app.build_host != host
  end

  def build_image
    record_target_build
    deployment.mark_deploying!

    dockerfile = app.dockerfile_path.presence || "Dockerfile"
    tags = [ "-t #{esc(image_ref(release_tag))}" ]
    tags << "-t #{esc("#{app.image_name}:latest")}"
    # As Docker reads the path: "gone/../Dockerfile" is one, whether "gone" exists or not.
    unless run("cd #{esc(app_dir)} && test -f #{esc(Pathname.new(dockerfile).cleanpath)}")
      return fail_step("There is no #{dockerfile} in the repository. Conductor builds a docker app from its Dockerfile: " \
                       "add one, or set the app's Dockerfile path.")
    end
    run_streamed("cd #{esc(app_dir)} && docker build #{tags.join(' ')} -f #{esc(dockerfile)} .")
  end

  # A release is the image that a tag names TODAY, kept under a tag of this app's own:
  # the publisher can move theirs, and a rollback needs the one that ran here.
  def pull_image
    record_target_build
    deployment.mark_deploying!

    source = app.source_image
    said = +""
    return fail_with("Could not pull #{source} on #{app.server.name}. Check the name and the tag, and that it can be pulled without a login.") unless run_streamed("docker pull #{esc(source)}") { |data| said << data }

    # What THIS pull fetched. By the name alone it could be what another app on the
    # server pulled a moment later.
    digest = said[/^Digest: (sha256:\h{64})\s*$/, 1]
    return fail_with("Docker on #{app.server.name} did not say which image it pulled for #{source}. Nothing was stopped; try again, or give the image by its digest.") unless digest || source.include?("@")
    pulled = digest ? "#{source.split("@").first.sub(%r{:[^:/]+\z}, "")}@#{digest}" : source
    return false unless run("docker image inspect -f '{{.Id}}' #{esc(pulled)}")

    image_id = ssh.output.to_s[/sha256:\h{64}/]
    return fail_with("Docker on #{app.server.name} did not say which image #{source} is") if image_id.blank?

    @image_release = image_id.delete_prefix("sha256:").first(12)

    log "#{source} is image #{@image_release}"
    # A commit the deploy was started with is not what this release is.
    deployment.update!(commit_sha: nil) if deployment.commit_sha.present?
    run("docker tag #{esc(image_id)} #{esc(image_ref(release_tag))}")
  end

  # The immutable tag for this release. Falls back to the deployment id when no
  # SHA is known, so an image is never left with only a mutable tag.
  def release_tag
    @image_release || deployment.commit_sha.presence&.first(12) || "d#{deployment.id}"
  end

  def image_ref(tag) = "#{app.image_name}:#{tag}"

  # Every value below is operator-editable and reaches a REMOTE SHELL. slug is
  # format-validated at the model, but repository_url, branch, dockerfile_path,
  # image_name, health_check_path and the docker network are not — so escaping
  # here is the boundary, not a nicety.
  def esc(value) = Shellwords.escape(value.to_s)

  # ONE PLACE, shared with DockerRollback. This used to be a second copy of that
  # logic and the two had already drifted — this one redacted secrets from the log,
  # the rollback one did not redact at all, so a rollback wrote every credential into
  # the deployment record in clear.
  #
  # Sensitive values now travel in a 0600 file uploaded over scp rather than as `-e`
  # arguments, so they are not readable in the host process table for the life of the
  # command. They ARE still in the container's environment and still visible to
  # `docker inspect` — inherent to env vars, and stated so the flag cannot
  # over-promise.
  def deploy_env = @deploy_env ||= DeployEnv.new(app, server: app.server, deployment_id: deployment.id)

  def deploy_env_flags(redacted: false) = deploy_env.flags(redacted: redacted)

  # A DEPLOY STEP, and deliberately BEFORE anything destructive. An unsupported
  # value or a failed upload discovered after the incumbent has been stopped is an
  # outage caused by a validation we could have run first — so the environment is
  # settled while the old container is still serving.
  def upload_env_file
    return true unless deploy_env.file_needed?
    return true if deploy_env.upload!(ssh)

    fail_with("could not write the environment file to #{app.server.name}: #{ssh.error}")
    false
  rescue DeployEnv::Unsupported => e
    # Raised before the incumbent is touched, so nothing is down.
    fail_with("#{e.message} Nothing was changed — the running container is untouched.")
    false
  end

  def remove_env_file! = deploy_env.remove!(ssh)

  # Reporting a cleanup failure must never become the failure. `log` persists and
  # broadcasts, and both can fail precisely when a deploy is already going wrong —
  # so a problem tidying up must not replace the original error.
  def report_cleanup_failure(what, error = nil)
    detail = error ? ": #{error.message}" : " — it may still hold sensitive values"
    log "WARNING: could not remove the #{what}#{detail}"
  rescue StandardError
    # THE FALLBACK MUST NOT RAISE EITHER. A logger can be misconfigured, its device
    # can be full or closed, and this runs in an ensure — so an exception here would
    # replace the deployment's real error with a logging failure, or escape the
    # ensure entirely and skip the cleanup that follows. Nothing about tidying up is
    # worth losing the actual outcome over.
    begin
      Rails.logger.warn("[Deploy:#{app.slug}] could not remove the #{what}#{detail}")
    rescue StandardError
      nil
    end
  end

  # Stop whatever is actually serving, resolved by label — not just the fixed
  # name. An app that previously deployed zero-downtime runs as
  # app-<id>-r<rev>-<sha>, and it can fall back to this path by losing its
  # domain, edge or network. Stopping only conductor-<slug> would then leave the
  # old release running: two releases at once, or a port conflict on start.
  def stop_old_container
    probe = app.container_flags_probe(image_ref(release_tag))
    return fail_with("#{app.server.name} refused the app's storage or limits — nothing was stopped, the running release is untouched") if probe && !run(probe)

    # ALL of them, not the first. The shared resolver returns one id (head -n1),
    # which left a second leftover running — exactly the split-container/port
    # conflict this step exists to prevent.
    keys = ([ app.resource_key ] + app.kamal_service_candidates).uniq.map { |k| esc(k) }.join(" ")
    run(%(for s in #{keys}; do ) +
        %(for cid in $(docker ps -aq -f "label=service=$s"); do ) +
        %(docker stop "$cid" >/dev/null 2>&1; docker rm "$cid" >/dev/null 2>&1; done; done; true))
    # And the fixed name, for anything the label lookup could not see.
    run("docker stop #{Shellwords.escape(app.container_name)} 2>/dev/null || true")
    run("docker rm #{Shellwords.escape(app.container_name)} 2>/dev/null || true")

    # Asked on its own, so that it also answers for a command above whose end was lost,
    # and twice, because the app is down by now: one lost answer must not leave it there.
    gone = %(for s in #{keys}; do left=$(docker ps -q -f "label=service=$s") && [ -z "$left" ] || exit 1; done; ) +
           %(left=$(#{app.running_container_command(app.container_name)}) && [ -z "$left" ])
    return true if run(gone) || run(gone)

    fail_with("Conductor could not make sure that the old release of #{app.name} stopped on #{app.server.name}, " \
              "so the new one was not started. Look at the server, then deploy again.")
  end

  def start_container
    published_port = app.published_port
    runtime_port = app.runtime_port

    # Kamal-compatible labels (ADR 0003): `kamal app logs/exec/console` locate a
    # container by its `service` label, never by name — so labelling here is what
    # hands docker apps the whole Kamal ops surface for free. The service value is
    # the STABLE resource key (ADR 0004), not the slug, so a rename can't orphan it.
    prefix = [
      "docker run -d",
      "--name #{app.container_name}",
      "--restart unless-stopped",
      "--label service=#{Shellwords.escape(app.resource_key)}",
      "--label role=web",
      "--label destination=production",
      "--label conductor.infra_revision=#{app.infra_revision}",
      "--label conductor.release=#{Shellwords.escape(release_tag)}"
    ]
    prefix.concat(app.host_port_flags)
    prefix.concat(app.container_flags)
    # Join the shared docker network so a container-name DB host (conductor-postgres)
    # resolves — without it the app lands on the default bridge and crash-loops on
    # `could not translate host name`.
    prefix << "--network #{esc(app.deploy_network)}" if app.deploy_network.present?
    suffix = [
      "-e PORT=#{runtime_port}",
      "-e RAILS_ENV=production",
      "-e RAILS_LOG_TO_STDOUT=true",
      esc(image_ref(release_tag))
    ]
    docker_run = (prefix + [ deploy_env_flags ] + suffix).join(" ")
    # Redact secret env values in the logged/broadcast copy.
    display    = (prefix + [ deploy_env_flags(redacted: true) ] + suffix).join(" ")

    created = run(docker_run, display: display)

    if created
      # Get container ID
      container = container_id_of(app.container_name)
      if container.present?
        app.update!(container_id: container)
        true
      else
        false
      end
    else
      false
    end
  end

  # Zero-downtime needs two things: something that can redirect traffic, and a way
  # for the candidate to run without contending for the old container's host port.
  #
  #   kamal_proxy — targets container:port over the docker network, so the
  #                 candidate needs NO host port. Free.
  #   caddy       — targets host:port, so the candidate takes a SECOND, ephemeral
  #                 host port; Caddy is repointed at it, then the old one drains.
  #   otherwise   — the fixed host port IS the service. Nothing to swap; downtime
  #                 is a property of the app's shape, not a missing feature.
  def zero_downtime_cutover?
    return false if app.domain.blank?

    case app.server&.edge_type
    when "kamal_proxy" then app.deploy_network.present?
    when "caddy"       then true
    else false
    end
  end

  def proxy_targets_container? = app.server&.edge_type == "kamal_proxy"

  # A high, deterministic-ish port derived from the app id, so a candidate never
  # collides with the live port or with another app's candidate. Probed for
  # availability before use rather than assumed.
  def candidate_host_port
    @candidate_host_port ||= begin
      found = nil
      app.candidate_ports.each do |port|
        # Ask docker rather than `ss`: it is certainly present where we are about
        # to run a container, and `ss ... || echo FREE` reported a MISSING ss as
        # "free" — exactly backwards, and it would then fail to bind.
        run("docker ps --format '{{.Ports}}' | grep -q ':#{port}->' && echo BUSY || echo MAYBE_FREE")
        next unless ssh.output.to_s.include?("MAYBE_FREE")

        found = port
        break
      end
      found
    end
  end

  # Boot the new release under its own release-scoped name, with NO host port
  # binding — the proxy reaches it over the docker network, so it can run
  # alongside the container currently serving.
  def start_candidate
    name = app.release_container_name(deployment.commit_sha, deployment_id: deployment.id)
    @previous_container = resolve_serving_container
    earlier_attempt = container_id_of(name) unless @previous_container.nil?
    # No answer is not "nothing is running": what follows removes a container by name, and
    # it could be the one that serves.
    return fail_with("#{app.server.name} did not say which containers of #{app.name} are running. Nothing was changed.") if earlier_attempt.nil?

    log "Previous container: #{@previous_container.presence || '(none)'}"
    runtime_port = app.runtime_port

    # A retry can find a same-named candidate from a previous attempt. Removing it
    # blindly is an outage: if that attempt died between publishing the edge and
    # draining, the "leftover" candidate is what is SERVING. Only reclaim a
    # candidate the edge is not pointing at.
    if @previous_container.present? && @previous_container == earlier_attempt
      log "Candidate #{name} is the current serving container — reusing it rather than replacing"
      @candidate_name = name
      @candidate_container = @previous_container
      # A survivor of an earlier attempt may still be `--restart no` while already
      # serving. Repair that here rather than waiting for the promotion step: this
      # container is carrying traffic NOW, and every step between here and promotion
      # is a chance for the process to die and leave it unable to come back.
      run("docker update --restart unless-stopped #{Shellwords.escape(@candidate_container)}")
      return true
    end
    run("docker rm -f #{Shellwords.escape(name)} 2>/dev/null || true")

    prefix = [
      "docker run -d",
      "--name #{Shellwords.escape(name)}",
      # BORN EPHEMERAL, PROMOTED LATER (ADR 0006). A candidate is a thing that has
      # not won yet, and `unless-stopped` means "come back on daemon start unless a
      # human explicitly stopped you" — which nobody does to a deploy that failed
      # halfway. One candidate created this way outlived its abandoned cutover by
      # fifteen days, returning with every reboot and executing production jobs on
      # stale code. `--restart no` means the next reboot leaves it stopped instead
      # of resurrecting it, and #promote_candidate raises it to unless-stopped the
      # moment the edge starts serving it.
      "--restart no",
      *candidate_placement,
      *app.container_flags,
      "--label service=#{Shellwords.escape(app.resource_key)}",
      "--label role=web",
      "--label destination=production",
      "--label conductor.infra_revision=#{app.infra_revision}",
      "--label conductor.release=#{Shellwords.escape(release_tag)}",
      "--label conductor.candidate=true"
    ]
    suffix = [ "-e PORT=#{runtime_port}", "-e RAILS_ENV=production", "-e RAILS_LOG_TO_STDOUT=true", image_ref(release_tag) ]
    cmd = (prefix + [ deploy_env_flags ] + suffix).join(" ")
    display = (prefix + [ deploy_env_flags(redacted: true) ] + suffix).join(" ")

    @candidate_name = name # set BEFORE the start so any later failure can clean up
    # A start whose end was lost may have worked, and would work the app's jobs a second time.
    return discard_candidate("the new release could not be started") unless run(cmd, display: display)

    @candidate_container = container_id_of(name)
    return discard_candidate("candidate did not start") if @candidate_container.blank?

    true
  end

  def container_id_of(name) = first_id(app.running_container_command(name))

  # The first id in the answer, "" when there is none, nil when the server did not answer.
  # From stdout alone: a warning of the login shell on stderr is not an id.
  def first_id(command)
    result = run_for_result(command)
    result[:stdout].to_s.split.first.to_s if result[:success]
  end

  def candidate_running?
    @candidate_container.present? && container_id_of(@candidate_name).present?
  end

  # Where the candidate is reachable while it proves itself.
  def candidate_placement
    if proxy_targets_container?
      # No host port at all — the proxy reaches it over the docker network.
      [ "--network #{Shellwords.escape(app.deploy_network)}" ]
    else
      port = candidate_host_port
      raise "no free host port in this app's candidate window" if port.nil?

      parts = [ "-p 127.0.0.1:#{port}:#{app.runtime_port}" ]
      parts << "--network #{Shellwords.escape(app.deploy_network)}" if app.deploy_network.present?
      parts
    end
  end

  # Health-check the candidate over the docker network, by its container IP —
  # it has no host port to probe. Failure removes the candidate and leaves the
  # old container serving, so a bad release is a failed deploy, not an outage.
  def health_check_candidate
    # Whatever else happens, the candidate must be recorded as the thing the edge
    # will point at BEFORE the edge moves. Returning early without doing so
    # republished the OLD container id and then drained that container — a
    # deploy that reports success with nothing serving.
    return discard_candidate("candidate is not running") unless candidate_running?

    app.update!(container_id: @candidate_container)

    if app.health_check_path.blank?
      log "No health_check_path set — cutting over on running-state alone (configure one to gate this properly)"
      return true
    end

    url = candidate_health_url
    return discard_candidate("could not resolve the candidate's address") if url.nil?
    log "Health-checking candidate at #{url}"

    6.times do |i|
      sleep 5
      if run("curl -sf --max-time 5 #{Shellwords.escape(url)} > /dev/null && echo healthy") &&
         ssh.output.to_s.include?("healthy")
        log "Candidate healthy — safe to cut over"
        return true
      end
      log "Candidate health attempt #{i + 1}/6 failed, retrying..."
    end

    discard_candidate("candidate never became healthy")
  end

  # A private app with no host port is reached on the docker network, by the
  # container's IP, the same way a candidate is.
  def stop_first_health_url
    return "http://localhost:#{app.published_port}#{app.health_check_path}" if app.published_port.present?

    run("docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' #{Shellwords.escape(app.container_name)}")
    ip = ssh.output.to_s.split.first
    ip.present? ? "http://#{ip}:#{app.runtime_port}#{app.health_check_path}" : nil
  end

  def candidate_health_url
    port = app.runtime_port
    return "http://127.0.0.1:#{candidate_host_port}#{app.health_check_path}" unless proxy_targets_container?

    run("docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' #{Shellwords.escape(@candidate_name)}")
    ip = ssh.output.to_s.split.first
    return nil if ip.blank?

    "http://#{ip}:#{port}#{app.health_check_path}"
  end

  # The old container only goes once traffic is already on the candidate.
  # PROMOTE BEFORE THE EDGE MOVES. This took three attempts to place, and the two
  # wrong ones are the argument for where it is now.
  #
  # Promoting after the drain left the candidate serving as production while still
  # `--restart no`, with the incumbent already deleted — an interruption there left
  # production both ephemeral and irreplaceable. Promoting after the edge swap
  # merely narrowed that window instead of closing it, and left a genuinely
  # inconsistent terminal state on failure: edge on the candidate, deploy marked
  # failed, nothing serving durably.
  #
  # Running BEFORE republish_edge_route removes the window entirely. The candidate
  # has passed its health check but carries no traffic yet, so a failure here costs
  # nothing: the edge has not moved, the incumbent is still serving, and the normal
  # cutover compensation discards the candidate. There is never an instant where
  # something serving production is `--restart no`.
  #
  # The cost is the mirror risk — a promoted candidate that never wins would survive
  # a reboot as an orphan. That window is two steps wide and covered by
  # #compensate_failed_cutover, and an orphan is now DETECTED by release comparison,
  # while an ephemeral production container is an outage nobody is watching for.
  # Given one of the two must exist, this is the one to keep.
  #
  # NOT a relabel. Docker labels are immutable after creation, so the container
  # cannot be re-badged and `conductor.candidate=true` stays on it for life. That is
  # why identity is decided by comparing the container's `conductor.release` against
  # Conductor's own last successful deployment, never by trusting the label — see
  # ResidueDetector#check_live_candidate_containers, which reported a live release as
  # an orphan back when it trusted it.
  def promote_candidate
    return true if @candidate_container.blank?

    if run("docker update --restart unless-stopped #{Shellwords.escape(@candidate_container)}")
      log "Promoted #{@candidate_name} to a release: restart policy is now unless-stopped"
      return true
    end

    # THE CANDIDATE MAY BE THE INCUMBENT. The reuse branch adopts a container that is
    # already carrying traffic, and discarding it here would `docker rm -f` the live
    # site to fix a restart policy. Fail loudly and touch nothing: a container that
    # serves but would not survive a reboot is a problem to repair by hand, not an
    # outage to cause on purpose.
    if @candidate_container == @previous_container
      return fail_step("#{@candidate_name} is ALREADY SERVING and could not be promoted to " \
                       "`--restart unless-stopped`. It has deliberately NOT been removed — it is the " \
                       "live container. It will not come back after a reboot until you run " \
                       "`docker update --restart unless-stopped #{@candidate_name}` on the box.")
    end

    # Otherwise nothing has moved yet, so this is an ordinary pre-cutover failure:
    # discard the candidate and leave the incumbent serving, exactly as a failed
    # health check does. Restore the recorded container first — leaving container_id
    # pointing at a container about to be removed is how the record starts lying.
    app.update!(container_id: @previous_container.presence)
    discard_candidate("#{@candidate_name} could not be promoted to `--restart unless-stopped`, " \
                      "so it would not survive a reboot — refusing to move traffic onto it")
  end

  def drain_previous_container
    return true if @previous_container.blank?
    return true if @previous_container == @candidate_container

    log "Draining previous container #{@previous_container}"
    stopped = run(app.stop_container_command(@previous_container))
    removed = stopped && run("docker rm #{Shellwords.escape(@previous_container)} 2>/dev/null || true")
    # The fixed legacy name must be free for the next stop-first deploy, and a
    # dead container holding it would also confuse the ops CLI.
    run("docker rm -f #{Shellwords.escape(app.container_name)} 2>/dev/null || true") if stopped

    # Traffic is already on the candidate, so a failed drain is not an outage —
    # but it leaves two containers running, which must not pass as success.
    return true if stopped && removed

    fail_step("traffic moved to the new release, but draining #{@previous_container} failed — " \
              "both containers may still be running; remove the old one by hand")
  end

  # Whatever is serving right now: the labelled container if there is one,
  # otherwise the legacy fixed name (apps deployed before ADR 0003/0004). nil when the
  # server did not answer.
  def resolve_serving_container
    found = first_id("docker ps -q -f label=service=#{Shellwords.escape(app.resource_key)} 2>/dev/null")
    found == "" ? container_id_of(app.container_name) : found
  end

  # NEVER REMOVE THE CONTAINER THAT IS SERVING. On a retry, start_candidate adopts a
  # same-named survivor precisely because removing it would be an outage — and then
  # every failure path called this and removed it anyway. The guard lives HERE rather
  # than in one caller: health-check failure and the cutover compensation both arrive
  # by their own routes, and a protection only one of three paths honours is not a
  # protection.
  def discard_candidate(reason)
    if @candidate_container.present? && @candidate_container == @previous_container
      log "ERROR: #{reason}"
      # REFUSING TO DELETE IS NOT THE SAME AS KNOWING IT IS SAFE. resolve_serving_container
      # picks the first running container carrying the service label; it does not ask
      # the edge which one is actually receiving traffic. So this container is either
      # the incumbent (deleting it is an outage) or a leftover from an interrupted
      # attempt (leaving it is an orphan). We cannot tell them apart here, and the
      # asymmetry decides: an outage is worse than an orphan.
      #
      # But an orphan nobody is told about is how this fleet lost twelve days to a
      # second live copy sharing a queue. So it is said loudly, and the residue check
      # is the thing that finds it if this was the wrong guess.
      log "Left #{@candidate_name} (#{@candidate_container}) RUNNING and did not remove it: it is " \
          "the container this deploy adopted as already-serving. If the edge is in fact pointing " \
          "somewhere else, this is now an orphan — run a residue check for #{app.name} to confirm, " \
          "because a second live copy of an app is invisible to every external health check."
      return false
    end

    log "ERROR: #{reason} — removing the candidate; the previous release keeps serving"
    run("docker rm -f #{Shellwords.escape(@candidate_name)} 2>/dev/null || true") if @candidate_name.present?
    false
  end

  def health_check
    return true if app.health_check_path.blank?
    url = stop_first_health_url
    return fail_step("could not resolve the container's address for the health check") if url.nil?

    # Wait for container to be ready (max 60 seconds)
    log "Waiting for health check at #{url}"

    6.times do |i|
      sleep 10
      if run("curl -sf #{esc(url)} > /dev/null && echo 'healthy'") && ssh.output&.include?("healthy")
        log "Health check passed!"
        return true
      end
      log "Health check attempt #{i + 1}/6 failed, retrying..."
    end

    log "Health check failed after 60 seconds"
    false
  end

  # A Kamal artifact still carries the Rails release contract even though Kamal
  # no longer drives the roll. Run the schema gate inside the proven candidate
  # before traffic moves. Plain Docker artifacts may not be Rails applications,
  # so they retain their existing opt-out until migrations become an explicit
  # capability instead of an artifact convention.
  # THIS GATE WAS UNREACHABLE. It opened with `return true unless app.kamal?` — but
  # AppDeployer serves DOCKER apps only: native goes to NativeDeployer and kamal to
  # KamalDeployer. So the gate, written and wired into both step lists, had never run
  # for a single app.
  #
  # WHETHER AN APP MIGRATES IS DECLARED, NOT PROBED. Two probes were written and both
  # could fail OPEN: `test -f bin/rails` returns 1 for a denied path traversal as well
  # as a missing file, and running it needs `--entrypoint sh`, which bypasses any `cd`
  # the real entrypoint performs — so an image that runs Rails fine can be read as
  # "does not migrate" and skipped silently. A guess that fails open on the safety
  # check is worse than no check, because it looks like one.
  #
  # `migrates` defaults to true. An app that genuinely cannot migrate fails loudly
  # once and is corrected; the opposite default loses the gate quietly forever.
  #
  # IT RUNS IN A ONE-OFF CONTAINER, BEFORE ANYTHING IS DESTROYED. Running it against
  # the new release container meant the stop-first path had already removed the
  # incumbent — so a failed migration left the app DOWN while the log claimed "the
  # previous release keeps serving". A throwaway container from the new image needs
  # no host port, so it cannot collide with the incumbent, and a failure means
  # nothing has been touched yet.
  def run_gated_migrations
    return run_configured_migration if app.migrate_command.present?

    unless app.migrates?
      # NAG EVERY DEPLOY, don't just note it once.
      #
      # Nothing turns this off by itself — there is deliberately no backfill and no
      # inference, because both earlier attempts at one were wrong in opposite
      # directions. So an app reaching this line was switched off by a person, and
      # the only question is whether they still mean it.
      #
      # For an app with no database that is correct and this line is noise. For a
      # Rails app it is the difference between a caught failure and 500s nobody
      # traces back to a schema. We cannot tell which from here — probing the image
      # is what failed open twice — so it says what actually goes wrong and lets a
      # human settle it.
      log app.migration_gate_off_warning if app.rails?
      return true
    end

    log "=== gated migrations: bin/rails db:migrate (one-off container, incumbent untouched) ==="
    unless run(migration_command("bin/rails db:migrate"))
      return fail_with("db:migrate failed — nothing was stopped, the running release is untouched. " \
                       "If this app does not run migrations, clear its `migrates` setting rather " \
                       "than leaving the gate to fail every deploy.")
    end

    unless run(migration_command("bin/rails db:abort_if_pending_migrations"))
      return fail_with("pending migrations remain after db:migrate — nothing was stopped, the " \
                       "running release is untouched")
    end

    true
  end

  # The app's own migration command, in the same one-off container shape as the
  # gate above, with the migration-only secrets in an env file of their own that
  # exists only for this command. The post-deploy check stays: abort_if_pending
  # after it, unless the app says it does not migrate the Rails way.
  def run_configured_migration
    menv = DeployEnv.new(app, server: app.server, deployment_id: deployment.id, migration: true)
    started = Time.current
    log "=== pre-swap migration: #{migration_scrubber.command(app.migrate_command)} (one-off container, incumbent untouched) ==="
    unless menv.upload!(ssh)
      record_migration(started, status: "failed", exit_code: nil, output: "could not write the migration env file")
      return fail_with("could not write the migration env file to #{app.server.name} — nothing was migrated " \
                       "and nothing was stopped")
    end

    words = Shellwords.split(app.migrate_command).map { |w| esc(w) }.join(" ")
    command = migration_command(words, env: menv)
    # Scrub the RAW command, then escape it for display: escaping first turns a
    # secret like ab$cd into ab\$cd, which a literal-value scrub no longer matches.
    shown = Shellwords.split(migration_scrubber.command(app.migrate_command)).map { |w| esc(w) }.join(" ")
    log "> #{migration_command(shown, env: menv, redacted: true)}"
    result = ssh.execute_with_status(command)
    ok = result[:success]
    output = migration_scrubber.scrub([ result[:output], result[:stderr] ].compact_blank.join("\n"))
    log(ok ? output : "FAILED (exit #{result[:exit_code].inspect}): #{output}") if output.present? || !ok
    record_migration(started, status: ok ? "succeeded" : "failed",
                     exit_code: result[:exit_code] || (ok ? 0 : nil), output: output)
    unless ok
      return fail_with("pre-swap migration `#{migration_scrubber.command(app.migrate_command)}` failed — nothing was stopped, the " \
                       "running release is untouched")
    end
    return true unless app.migrates?

    return true if run(migration_command("bin/rails db:abort_if_pending_migrations"))

    fail_with("pending migrations remain after `#{migration_scrubber.command(app.migrate_command)}` — nothing was stopped, the running " \
              "release is untouched")
  rescue DeployEnv::Unsupported => e
    record_migration(started, status: "failed", exit_code: nil, output: e.message)
    fail_with("#{e.message} Nothing was migrated or stopped.")
  ensure
    begin
      menv&.remove!(ssh)
    rescue StandardError => e
      report_cleanup_failure("migration env file", e)
    end
  end

  def migration_scrubber = @migration_scrubber ||= MigrationOutputScrubber.new(app, server: app.server)

  def record_migration(started, status:, exit_code:, output:)
    deployment.update!(migration: {
      "command" => migration_scrubber.command(app.migrate_command), "image" => image_ref(release_tag), "server" => app.server&.name,
      "status" => status, "exit_code" => exit_code, "output" => output.to_s.last(PreSwapMigration::OUTPUT_LIMIT),
      "started_at" => started.iso8601, "finished_at" => Time.current.iso8601
    })
  end

  # `--rm` and no published port: it cannot collide with the incumbent, and it leaves
  # nothing behind. It carries the same env the release will, because a migration
  # needs the same DATABASE_URL the app will use — and the SAME image reference the
  # container start uses, so the schema is verified against the code that will serve.
  def migration_command(command, env: deploy_env, redacted: false)
    # A configured migration carries a migrator credential, and a failing one
    # prints it; the daemon keeps and forwards nothing (see PreSwapMigration).
    parts = [ env.equal?(deploy_env) ? "docker run --rm" : "docker run --rm --log-driver none" ]
    parts << "--network #{esc(app.deploy_network)}" if app.deploy_network.present?
    parts.concat(app.container_flags)
    parts << env.flags(redacted: redacted)
    parts << "-e RAILS_ENV=production"
    parts << esc(image_ref(release_tag))
    parts << command
    parts.reject(&:blank?).join(" ")
  end

  def run_seeds_if_requested
    return true unless app.seed_on_next_deploy?

    log "=== running seeds (requested): bin/rails db:seed ==="
    digest = seeds_digest
    succeeded = run_in_release("bin/rails db:seed")
    output = ssh.output.to_s.last(4000)

    app.seed_applications.create!(
      status: succeeded ? "succeeded" : "failed",
      digest: digest,
      applied_at: Time.current,
      output: output
    )
    app.update_columns(seed_on_next_deploy: false)

    return true if succeeded

    fail_release_gate("db:seed failed — seed run recorded as failed; the previous release keeps serving")
  end

  def run_in_release(command)
    run("docker exec #{esc(release_container_name)} #{command}")
  end

  # Ask the container, do not infer from deploy_method. A docker app may be Rails,
  # a Go binary, or a static site; only the image knows.
  def release_can_migrate?
    run("docker exec #{esc(release_container_name)} test -x bin/rails")
  end

  def release_container_name
    @candidate_name.presence || app.container_name
  end

  def seeds_digest
    return nil unless run("test -f #{esc(app_dir)}/db/seeds.rb && sha256sum #{esc(app_dir)}/db/seeds.rb || true")

    ssh.output.to_s[/\b[0-9a-f]{64}\b/]
  end

  # Before edge publication, a failed release gate is compensatable: restore
  # the recorded incumbent and discard only the unserved candidate. Stop-first
  # shapes have no incumbent left to preserve, so leave their running container
  # available for diagnosis while still failing the deployment.
  def fail_release_gate(message)
    unless @candidate_name.present?
      log "ERROR: #{message}"
      return false
    end

    app.update!(container_id: @previous_container.presence) if @previous_container != @candidate_container
    discard_candidate(message)
  end

  # A docker deploy replaces the container, which changes the container id the
  # edge must point at. kamal-proxy routes to a specific container, so unless the
  # route is republished it keeps targeting the REMOVED container and every
  # request 502s while the deployment happily reports success.
  #
  # Deliberately runs AFTER health_check: the new container is already serving
  # before we move the edge, so the cut-over is the last step and the old target
  # is never dropped in favour of something unproven.
  #
  # Caddy edges are untouched — a host-Caddy route points at a stable host:port,
  # not a container id, so replacing the container is invisible to it.
  def republish_edge_route
    return true if app.domain.blank?

    case app.server&.edge_type
    when "kamal_proxy"
      # The proxy targets the container itself, so it MUST move on every
      # replacement — this is the observed production failure.
      container = app.container_id.presence
      return fail_step("no container id recorded — cannot repoint the edge") if container.blank?

      publish_edge("#{container}:#{app.runtime_port}")
    when "caddy"
      # Caddy targets a loopback host:port. On the zero-downtime path that is the
      # candidate's ephemeral port; on the stop-first path the app's own port is
      # unchanged, so there is nothing to repoint.
      return true unless zero_downtime_cutover? && @candidate_host_port

      publish_edge("127.0.0.1:#{@candidate_host_port}")
    else
      true
    end
  end

  # How long a route change that is already running is waited for. One takes a minute or
  # so. A cutover that gives up here has moved nothing yet.
  EDGE_WAIT = 120

  def publish_edge(upstream)
    EdgeLock.hold(app, wait: EDGE_WAIT) { move_edge(upstream) }
    true
  # Nobody knows which container has the traffic, so both stay: a spare container is
  # cheaper than the one that serves.
  rescue EdgeMove::Unclear => e
    fail_step("edge republish failed: #{e.message}. Both containers were left running " \
              "(#{[ @previous_container, @candidate_name ].compact_blank.join(' and ')}): " \
              "look at the routes on #{app.server.name}, then deploy again")
  # Any edge failure, not just the two typed ones — reaching the outer rescue
  # would skip compensation and strand both the candidate and a database row
  # pointing at a container that never took traffic.
  rescue StandardError => e
    compensate_failed_cutover
    fail_step("edge republish failed: #{e.message}")
  end

  def move_edge(upstream)
    app.reread_domain
    # Taken away while this was building. The job that was started by that removes its route.
    return note("The app has no domain any more, so no route was made") if app.domain.blank? && proxy_targets_container?

    log "Republishing #{app.domain} (#{app.server.edge_type}) -> #{upstream}"
    moved = EdgeMove.new(app, ssh: ssh).to(upstream)
    note "Edge published (#{moved.join(', ')})"
    DomainRoute.deployed!(app)
  end

  # Said after traffic has moved, when an error would undo the cutover and remove the
  # container that is serving.
  def note(message)
    log message
  rescue StandardError => e
    Rails.logger.warn("[Deploy:#{app.slug}] could not log #{message.inspect}: #{e.class}: #{e.message}")
  end

  # Undo what a half-finished cutover changed. The old container is still serving
  # and the edge still points at it, so the candidate must go and the recorded
  # container id must go back.
  def compensate_failed_cutover
    return if @candidate_name.blank?

    app.update!(container_id: @previous_container.presence) if @previous_container != @candidate_container
    discard_candidate("cutover failed after the candidate started")
  end

  def fail_step(message)
    log "ERROR: #{message}"
    false
  end

  # Retain prior releases so a rollback target exists (ADR 0003). The previous
  # `docker image prune -f` deleted the very artifact that makes rollback
  # possible — which is why docker apps appeared to "not support" it.
  #
  # Keeps the newest RETAINED_RELEASES tagged images for this app and removes
  # older ones; dangling (untagged) layers are still pruned, since those are
  # genuinely nobody's rollback target.
  RETAINED_RELEASES = 5

  def cleanup
    # Keep the tags of the last RETAINED_RELEASES SUCCESSFUL deploys, not merely
    # the newest images: every failed candidate build also produces a tag, so a
    # run of failures would otherwise evict the known-good rollback targets the
    # retention count promises.
    # Scoped to this runtime: a Kamal-era release consuming a docker app's slots
    # would evict genuinely usable rollback targets.
    keep = Deployment.rollback_releases(app).first(RETAINED_RELEASES).map(&:release_version)
    keep = (keep + [ release_tag ]).uniq.map { |t| Shellwords.escape(t) }
    keep_pattern = keep.map { |t| "-e '^#{t}$'" }.join(" ")

    run(%(docker images --format '{{.Tag}}' #{Shellwords.escape(app.image_name)} ) +
        %(| grep -v '^latest$' | grep -v #{keep_pattern} ) +
        %(| xargs -r -I{} docker rmi #{Shellwords.escape(app.image_name)}:{} 2>/dev/null || true))
    # Dangling layers only — never a tagged release we intend to keep.
    run("docker image prune -f 2>/dev/null || true")
    true
  end
end
