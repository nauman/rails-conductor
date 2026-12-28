class UpdateAppTool
  include ActorScoped

  include OrgResolvable

  DEFINITION = {
    name: 'update_app',
    description: "Update an app's configuration (deploy method, repository, branch, domain, port, notes, home server).",
    input_schema: {
      type: 'object',
      properties: {
        app_id:         { type: 'integer', description: 'App id (or use app_name)' },
        app_name:       { type: 'string',  description: 'App name (or use app_id)' },
        server_id:      { type: 'integer', description: "Set the app's home server by id (or server_name) — corrects/adopts where Conductor records the app lives (e.g. after a hand-moved deploy). Org-scoped." },
        server_name:    { type: 'string',  description: "Set the app's home server by name (or server_id)." },
        deploy_method:  { type: 'string',  description: 'One of: docker, native, kamal' },
        repository_url: { type: 'string',  description: 'Git repository URL' },
        branch:         { type: 'string',  description: 'Deploy branch' },
        app_root:       { type: 'string',  description: 'Monorepo only: path from the repository root to the Rails app (e.g. apps/web). Blank means the app IS the repo root.' },
        domain:         { type: 'string',  description: "Public domain. On a server with kamal-proxy, a running docker app is reachable there over HTTPS shortly after; send the same domain again to retry. `route` in the answer, and app_detail, say how it went." },
        port:           { type: 'integer', description: 'App port' },
        notes:          { type: 'string',  description: 'Free-form deploy notes (surfaced in fleet_status + API)' },
        app_type:       { type: 'string', enum: AppType::KEYS, description: 'What the app is. Changing it does not change its other settings: when it stops being rails, send migrates and health_check_path too.' },
        health_check_path: { type: 'string', description: 'Path that answers 200 when the app is up' },
        dockerfile_path: { type: 'string', description: 'Dockerfile, relative to the repository root' },
        source_image:      { type: 'string',  description: "An image somebody publishes, with its tag or digest (ghcr.io/acme/shop:v1.2.0), instead of building a repository. Docker apps only. Set PORT in the app's environment to the port the image listens on." },
        volumes:           { type: 'array', items: { type: 'string' }, description: 'Storage that outlives a release, each as name:/path/in/container (uploads:/app/uploads). Docker apps only. The new and the old release share it for a moment during a deploy.' },
        memory_limit:      { type: 'string', description: 'Most memory the container may use (512m, 2g). Docker apps only.' },
        cpu_limit:         { type: 'number', description: 'Most CPUs the container may use (0.5, 2). Docker apps only.' },
        pids_limit:        { type: 'integer', description: 'Most processes and threads the container may have. Docker apps only.' },
        migrates:       { type: 'boolean', description: 'Run db:migrate before each release (rails apps)' },
        deploy_hold:    { type: 'boolean', description: 'Hold deploys for this app (deploy preflight blocks). Set true when a coordination thread is owed; set false to clear.' },
        deploy_hold_reason: { type: 'string', description: 'Why the deploy is held (shown in the preflight block message).' },
        seed_on_next_deploy: { type: 'boolean', description: 'One-shot: run db:seed on the next deploy and record it to the seed ledger, then auto-clear.' },
        migrate_command: { type: 'string', description: "Pre-swap migration: a command run from the NEW image in a one-off container on the app's server BEFORE traffic switches (e.g. bin/migrate, bin/rails db:migrate, or any command). Gets the app's env plus its migration-only secrets (set_env scope: migration). A failure stops the deploy. Blank clears it." },
        seeds_needed:    { type: 'boolean', description: 'false = this app has no deploy seeds; the preflight stops warning about an empty seed ledger.' },
        build_venue:     { type: 'string', enum: %w[control target], description: "Where the image is built: control (Conductor's box) or target (the app's own server). Choosing one clears the 'has not chosen where it builds' preflight warning." }
      },
      required: []
    }
  }.freeze

  UPDATABLE = %w[deploy_method repository_url branch app_root domain port notes deploy_hold deploy_hold_reason
                 seed_on_next_deploy migrate_command seeds_needed build_venue
                 app_type health_check_path dockerfile_path migrates
                 source_image volumes memory_limit cpu_limit pids_limit].freeze

  def initialize(user:)
    @user = user
  end

  def call(input)
    app = find_app(input)
    return Result.fail("App not found: #{input['app_id'] || input['app_name']}") unless app

    attrs = UPDATABLE.each_with_object({}) { |k, h| h[k] = input[k] if input.key?(k) }

    # Home-server change: resolve name/id to a server the actor may touch; the App
    # model's same-organization validation rejects a cross-org server on update.
    if input.key?("server_id") || input.key?("server_name")
      srv = find_server(input)
      return Result.fail("Server not found: #{input['server_id'] || input['server_name']}") unless srv
      attrs["server_id"] = srv.id
    end

    return Result.fail("Nothing to update. Provide at least one field.") if attrs.empty?

    if attrs.key?("deploy_method") && !App::DEPLOY_METHODS.include?(attrs["deploy_method"])
      return Result.fail("Invalid deploy_method: #{attrs['deploy_method']} (use docker, native, or kamal)")
    end

    if attrs["deploy_method"] == "kamal" && !app.kamal? && !app.control_plane_permitted?
      return Result.fail(App::KAMAL_UNAVAILABLE)
    end

    # Form fields route through the choke point (ADR 0004) so a box move or a
    # deploy-method switch records a revision instead of being refused.
    unless AppFormChange.update(app, attrs, user: @user, reason: "updated via MCP")
      return Result.fail(app.errors.full_messages.join(', '))
    end

    app.route_domain! if app.domain.present? && attrs.key?("domain") && !app.saved_change_to_domain? && DomainRoute.handles?(app)

    Result.ok({
      id:            app.id,
      app:           app.name,
      deploy_method: app.deploy_method,
      repository_url: app.repository_url,
      app_root:       app.app_root,
      domain:        app.domain,
      route:         app.route_status,
      notes:         app.notes,
      migrate_command: app.migrate_command,
      seeds_needed:  app.seeds_needed,
      app_type:      app.app_type,
      health_check_path: app.health_check_path,
      migrates:      app.migrates,
      deploy_hold:   app.deploy_hold,
      build_venue:   app.effective_build_venue,
      source_image:  app.source_image,
      volumes:       app.volumes,
      memory_limit:  app.memory_limit,
      cpu_limit:     app.cpu_limit&.to_f,
      pids_limit:    app.pids_limit,
      message:       "Updated #{app.name}.",
      _organization: app.organization || resolve_organization(input).first
    })
  end

  private

end
