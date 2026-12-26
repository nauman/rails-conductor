class AppsController < ApplicationController
  include OperatorOnly
  # Destroying an app removes real infrastructure records; seeding runs
  # db:seed in production. Neither is an editor capability.
  owner_only :destroy, :destroy
  owner_only :execute, :toggle_seed_on_next_deploy
  owner_only :execute, :edge
  # Generating a deploy key destroys the existing encrypted private key and
  # stores a new one — a credential write, not app config.
  owner_only :credentials, :generate_deploy_key
  before_action :set_app, only: [ :show, :edit, :update, :destroy, :deploy, :stop, :restart, :logs, :jobs, :env_vars, :sync_status, :provision_database, :generate_deploy_key, :toggle_auto_deploy, :toggle_deploy_hold, :toggle_seed_on_next_deploy, :deploy_config, :toggle_self_describing, :update_runbook, :check_site, :put_behind_cloudflare, :route_domain, :edge ]
  # Needs @app loaded to compare against the requested repository.
  before_action :require_repository_capability!, only: :update

  def index
    @apps = current_organization.apps.includes(:server).order(created_at: :desc)
  end

  def show
    @deployments = @app.deployments.recent.limit(10)
    # Runtime keys first, then migration-only ones (labelled), so an operator can
    # see that a migrator credential exists without the runtime list implying the
    # app is given it.
    @env_variables = @app.env_variables.order(:key) + @app.migration_env_variables.order(:key)
    @preflight = DeployPreflight.new(@app).check if @app.deployable?
  end

  def new
    @app = current_organization.apps.new
    @servers = current_organization.servers.with_ssh.order(:name)
  end

  def edit
    @servers = current_organization.servers.with_ssh.order(:name)
  end

  def create
    @app = current_organization.apps.new(app_params)

    if @app.save
      redirect_to @app, notice: "App created successfully."
    else
      @servers = current_organization.servers.with_ssh.order(:name)
      render :new, status: :unprocessable_entity
    end
  end

  def update
    # Splits form fields (server, deploy method, DB shape) from ordinary config:
    # the former must bump infra_revision and record history (ADR 0004), and
    # App's guard refuses them otherwise — so a bare update would reject a
    # perfectly valid "move this app to another box".
    if AppFormChange.update(@app, app_params, user: current_user)
      redirect_to @app, notice: "App updated successfully."
    else
      @servers = current_organization.servers.with_ssh.order(:name)
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @app.destroy
    redirect_to apps_path, notice: "App deleted."
  end

  def deploy
    unless @app.deployable?
      return redirect_to @app, alert: "App is not deployable. Configure server and repository first."
    end

    # Explicit truthy only — ActiveModel's Boolean cast treats any non-false
    # string (e.g. "banana") as true, which would silently override a blocking
    # preflight. Force must be a deliberate true.
    force = %w[1 true t yes on].include?(params[:force].to_s.strip.downcase)
    _deployment, status, preflight = @app.start_deployment!(user: current_user, force: force)

    case status
    when :already_running
      redirect_to @app, alert: "A deployment is already in progress."
    when :blocked
      blockers = preflight.checks.select { |c| c.status == :fail }.map { |c| "#{c.label}: #{c.detail}" }
      redirect_to @app,
        alert: "Deploy blocked by preflight — #{blockers.join("; ")}. Resolve, or re-run with Force to override."
    else
      redirect_to @app, notice: "Deployment started. Check logs for progress."
    end
  end

  # Single authorized UI entrypoint for edge mutations. EdgeOperations keeps
  # Caddy and kamal-proxy semantics separate; the controller only supplies the
  # operator identity and translates the result into the normal app response.
  def edge
    operation = params[:operation].to_s
    unless %w[reconcile redeploy maintenance live].include?(operation)
      return edge_response(false, "Unknown edge operation '#{operation}'.")
    end

    confirmed = %w[1 true t yes on].include?(params[:confirm].to_s.strip.downcase)
    return edge_response(false, "Edge operation '#{operation}' requires confirmation.") unless confirmed

    result = EdgeOperations.new(@app, user: current_user).call(operation, message: params[:message])
    edge_response(true, "#{operation.humanize} completed for #{@app.name}.", result)
  rescue EdgeOperations::UnsupportedOperation => e
    edge_response(false, e.message)
  end

  def toggle_auto_deploy
    @app.update!(auto_deploy: !@app.auto_deploy)
    state = @app.auto_deploy? ? "enabled" : "disabled"
    redirect_to @app, notice: "Auto-deploy on push #{state}."
  end

  # Put this app's domain behind Cloudflare (proxy the DNS record + set SSL mode).
  def put_behind_cloudflare
    res = CloudflareCutover.new(@app).put_behind!
    redirect_to @app, (res.ok? ? { notice: res.message } : { alert: res.message })
  end

  # Fleet-wide: put every monitorable app behind Cloudflare (skips ones already done
  # via Cloudflare's idempotent PATCH). Reports a per-app summary.
  def put_all_behind_cloudflare
    apps = current_organization.apps.select(&:monitorable?)
    results = apps.map { |a| [ a.name, CloudflareCutover.new(a).put_behind! ] }
    ok = results.count { |_, r| r.ok? }
    failed = results.reject { |_, r| r.ok? }.map { |n, r| "#{n}: #{r.message}" }
    notice = "Put behind Cloudflare — #{ok}/#{results.size} succeeded."
    notice += " Issues: #{failed.join(' · ')}" if failed.any?
    redirect_to apps_path, notice: notice
  end

  # Ping the site now (on-demand) — same check the recurring monitor runs.
  def check_site
    if @app.monitorable?
      c = SiteMonitor.new(@app).check!
      redirect_to @app, notice: "Checked #{@app.domain} — #{c.status} (#{c.total_ms}ms)."
    else
      redirect_to @app, alert: "This app has no public domain to check."
    end
  end

  # Make the domain's route again: after the DNS record or the app was put right.
  def route_domain
    return redirect_to @app, alert: "This app's domain is not routed by Conductor." unless DomainRoute.handles?(@app) && @app.domain.present?

    @app.route_domain!
    redirect_to @app, notice: "Setting up #{@app.domain}…"
  end

  # One-shot seed request: the next deploy runs db:seed + records a SeedApplication,
  # then clears the flag. Makes the preflight "seeds" gate real.
  def toggle_seed_on_next_deploy
    # Only KamalDeployer consumes this flag; docker/native deploys would succeed
    # without ever running seeds and leave the flag stuck. Don't offer a promise
    # we can't keep.
    unless @app.kamal?
      return redirect_to @app, alert: "Seed-on-next-deploy is only supported for Kamal deploys (this app uses #{@app.deploy_method})."
    end

    @app.update!(seed_on_next_deploy: !@app.seed_on_next_deploy)
    msg = @app.seed_on_next_deploy? ? "Seeds will run on the next deploy." : "Seed-on-next-deploy cleared."
    redirect_to @app, notice: msg
  end

  # Threads gate: set/clear the deploy hold the preflight blocks on. An operator
  # holds while a coordination thread is owed, then clears it to let deploys run.
  def toggle_deploy_hold
    if @app.deploy_hold?
      @app.update!(deploy_hold: false, deploy_hold_reason: nil)
      # Surface any deploys that were refused while held, so the intent isn't lost —
      # the operator can re-trigger the latest commit now that the hold is gone.
      blocked = @app.deployments.blocked.recent
      if blocked.any?
        sha = blocked.first.commit_sha.to_s.first(7).presence || "the latest commit"
        redirect_to @app, notice: "Deploy hold cleared. #{blocked.count} deploy(s) were blocked while held (latest: #{sha}). Click Deploy to ship."
      else
        redirect_to @app, notice: "Deploy hold cleared."
      end
    else
      @app.update!(deploy_hold: true, deploy_hold_reason: params[:reason].presence || "Held by operator")
      redirect_to @app, alert: "Deploys held. The preflight will block until this is cleared."
    end
  end

  # Self-describing deploy config (ADR 0001): the REAL config/deploy.production.yml
  # + git-safe .kamal/secrets.production, generated from this app's record so
  # `kamal console -d production` works from the repo. Read-only preview to copy
  # into the repo (Kamal only for now).
  def deploy_config
    # ADR 0003 widens this beyond Kamal apps: a docker app needs a real deploy.yml
    # too, because that is what lets `bin/kamal app logs / exec / console` and
    # `kamal rollback` work against a Conductor-performed deploy. Native apps have
    # no containers for those commands to find, so they are still excluded.
    if @app.native?
      return redirect_to @app, alert: "Deploy config is for container deploys; this app runs natively."
    end
    @files = KamalConfig.new(@app).files

    respond_to do |format|
      format.html
      format.json { render json: { files: @files } }
    end
  end

  # Opt this app into ADR 0001: deploys write the generated overlay + secrets and
  # run `kamal deploy -d production`. Default off — flipping is per-app + reversible.
  def update_runbook
    values = params.require(:app).permit(:deploy_runbook, :expected_revision)
    AppRunbook.new(@app, actor: current_user).set_runbook(
      description: values[:deploy_runbook], expected_revision: values[:expected_revision]
    )
    redirect_to app_path(@app, anchor: "runbook"), notice: "Deploy runbook saved."
  end

  # ONE-WAY. Self-describing is compulsory for kamal apps (ADR 0003), so this is
  # how a grandfathered app adopts the contract — not a switch with two positions.
  # Leaving it as a toggle would offer an operator a move the model refuses, and the
  # refusal would surface as a validation error on a button that looks like it works.
  def toggle_self_describing
    if @app.self_describing?
      return redirect_to deploy_config_app_path(@app),
                         notice: "#{@app.name} already generates its own deploy config. " \
                                 "A kamal app cannot go back to hand-written secrets."
    end

    @app.update!(self_describing: true)
    redirect_to deploy_config_app_path(@app),
                notice: "#{@app.name} now generates its own deploy config and git-safe secrets. " \
                        "Deploy it and verify the release before migrating another app."
  end

  def stop
    unless @app.server.present? && @app.server.ssh_configured?
      return redirect_to @app, alert: "No server configured or SSH not available."
    end

    # execute_with_status, not execute: the latter doesn't inspect the remote
    # exit status, so a command that failed and printed to stderr still read as
    # success and the app was marked "stopped" while it kept running.
    result = SshConnection.new(@app.server).execute_with_status(ContainerCommand.stop(@app))

    if result[:output].to_s.include?(ContainerCommand::NO_CONTAINER)
      redirect_to @app, alert: "No running container found for this app — nothing to stop."
    elsif result[:success]
      @app.update!(status: "stopped")
      redirect_to @app, notice: "App stopped."
    else
      redirect_to @app, alert: "Failed to stop app: #{result[:stderr].presence || result[:output]}"
    end
  end

  def restart
    unless @app.restart_supported?
      return redirect_to @app, alert: "Restart is unavailable because this app has no server with usable SSH."
    end

    RestartAppJob.perform_later(@app.id)
    redirect_back fallback_location: @app, notice: "Restart initiated. Status will update shortly."
  end

  def logs
    @tail = [ (params[:tail] || 300).to_i, 2000 ].min
    if @app.server.present? && @app.server.ssh_configured?
      ssh = SshConnection.new(@app.server)
      command = @app.log_tail_command(@tail)
      ssh.execute(command)
      @logs = ssh.output.presence || ssh.error
    else
      @logs = "No server configured or SSH not available for this app."
    end

    respond_to do |format|
      format.html
      format.json { render json: { logs: @logs, updated_at: Time.current.iso8601 } }
    end
  end

  # Solid Queue (Rails default Active Job) health for this app, read straight
  # from its queue DB. Serves a lazy turbo-frame badge (fleet rollup), a full
  # page (deep view + link to mission_control-jobs), and JSON (refresh).
  def jobs
    @stats = SolidQueueStats.for(@app)

    respond_to do |format|
      format.html do
        if turbo_frame_request_id == "app_jobs_#{@app.id}"
          render partial: "apps/jobs_badge", locals: { app: @app, stats: @stats }
        else
          render :jobs
        end
      end
      format.json do
        render json: @stats.to_h.merge(workers_alive: @stats.workers_alive, healthy: @stats.healthy?)
      end
    end
  end

  def sync_status
    SyncContainerStatusJob.perform_later(@app.id)
    redirect_back fallback_location: @app, notice: "Status sync initiated."
  end

  # Generate (or regenerate) a read-only deploy key for cloning a private repo.
  def generate_deploy_key
    DeployKey.generate_for(@app)
    install = GithubDeployKeyInstaller.install(@app)
    if install[:installed]
      redirect_to @app, notice: "Deploy key generated and auto-added to #{install[:repo]} via GitHub integration."
    else
      redirect_to @app, notice: "Deploy key generated. Add the public key to GitHub (#{install[:reason]})."
    end
  rescue DeployKeyGenerator::Error => e
    redirect_to @app, alert: "Could not generate deploy key: #{e.message}"
  end

  # Give this app a Postgres database: on the shared cluster of its server if there is
  # one, else a Postgres of its own there.
  def provision_database
    return provision_on(@app.shared_cluster) if @app.shared_cluster

    own = AppPostgres.new(@app)
    if (refusal = own.refusal)
      return redirect_to @app, alert: refusal
    end

    database = own.start!
    redirect_to @app, notice: database.active? ? "#{@app.name} already has a database." : "Setting up Postgres for #{@app.name}."
  end

  def sync_all
    SyncContainerStatusJob.perform_later
    redirect_back fallback_location: root_path, notice: "Syncing all container statuses..."
  end

  def env_vars
    @env_variables = @app.env_variables.order(:key)
  end

  private

  # Composed here AND in the MCP tool, which is how the two paths drifted apart.
  # App owns the convention now; every caller asks it (ADR 0011). Scoped to the
  # CLUSTER's server, not the app's: an operator can provision on a box the app does
  # not run on, and asking "what is this app's database called" without saying where is
  # what the transfer case showed to be ambiguous.
  def provision_on(cluster)
    database = cluster.provision_database!(name: @app.database_name(server: cluster.server),
                                           username: @app.database_username(server: cluster.server),
                                           app: @app, companions: @app.rails? ? Database::RAILS_COMPANIONS : [])
    set = database.set_urls_on_app!
    redirect_to @app, notice: "Database provisioned for #{@app.name}." +
      (set.any? ? " The next deploy gives the app #{set.to_sentence}." : "")
  rescue PostgresClusterClient::Error, ActiveRecord::RecordInvalid => e
    redirect_to @app, alert: "Could not provision database: #{e.message}"
  end

  def set_app
    @app = current_organization.apps.find(params[:id])
  end

  def app_params
    params.require(:app).permit(
      :name, :slug, :app_type, :server_id, :port, :domain, :status,
      :repository_url, :branch, :app_root, :dockerfile_path, :image_name,
      :health_check_path, :ssl_enabled, :deploy_method, :notes, :self_managed,
      :migrates, :migrate_command, :seeds_needed, :build_venue,
      :source_image, :volumes, :memory_limit, :cpu_limit, :pids_limit
    )
  end

  def edge_response(success, message, result = nil)
    respond_to do |format|
      format.html { redirect_to @app, (success ? { notice: message } : { alert: message }) }
      format.json do
        render json: { success: success, message: message, result: result }, status: (success ? :ok : :unprocessable_entity)
      end
    end
  end

  # An editor deploys, and deploying ships code — that is the job, and creating a
  # new app with a chosen repo is ordinary work. Repointing an EXISTING app at a
  # different repository is a change of trust rather than of config: the app
  # owners rely on quietly starts building someone else's code. That stays with
  # owners. Branch is left editable — shipping a hotfix branch is exactly what
  # the editor role is for.
  # Both fields answer "what source does this app deploy". repository_url picks the
  # repository; app_root picks which tree inside it — and that tree supplies the
  # Dockerfile, config/deploy.yml and .kamal/secrets. Repointing an app at a
  # sibling directory therefore changes what gets built and which secrets are
  # read, with the blast radius of a repository change. See ADR 0017.
  # source_image is the same choice made another way: whose code runs.
  REPOSITORY_FIELDS = %i[repository_url app_root source_image].freeze

  def require_repository_capability!
    changed = REPOSITORY_FIELDS.select do |field|
      next false unless params[:app]&.key?(field)

      # Compare on the normalized value, and treat "" / whitespace as a real
      # change — CLEARING the repository is an owner-only repository change too
      # (it disables deploys), not a no-op to be waved through.
      params.dig(:app, field).to_s.strip != @app.public_send(field).to_s.strip
    end
    return if changed.empty?
    return if OperatorPolicy.can?(current_user, current_organization, :repository)

    field_label = { repository_url: "source repository", source_image: "source image", app_root: "app root" }.fetch(changed.first)
    redirect_to @app, alert: "Changing an app's #{field_label} requires an organization owner."
  end
end
