class CreateAppTool
  include OrgResolvable

  DEFINITION = {
    name: 'create_app',
    description: 'Create an app to deploy onto a server (docker or native), optionally with a domain, port, branch and deploy notes.',
    input_schema: {
      type: 'object',
      properties: {
        name:              { type: 'string',  description: 'App name' },
        repository_url:    { type: 'string',  description: 'Git repository URL to deploy from' },
        server_id:         { type: 'integer', description: 'Server id to deploy to (or use server_name)' },
        server_name:       { type: 'string',  description: 'Server name to deploy to (or use server_id)' },
        app_type:          { type: 'string',  description: 'What the app is; sets fitting defaults (health check, migrations). Default rails.', enum: AppType::KEYS },
        health_check_path: { type: 'string',  description: 'Path that answers 200 when the app is up. Default /up for rails, / for the others.' },
        dockerfile_path:   { type: 'string',  description: 'Dockerfile, relative to the repository root (default Dockerfile)' },
        migrates:          { type: 'boolean', description: 'Run db:migrate before each release. Default true for rails, false for the others.' },
        migrate_command:   { type: 'string',  description: 'Migration command run from the new image before traffic moves, for an app that does not migrate the Rails way' },
        deploy_method:     { type: 'string',  description: 'Deploy method: docker or native', enum: %w[docker native] },
        domain:            { type: 'string',  description: 'Optional public domain' },
        port:              { type: 'integer', description: 'Optional app port' },
        branch:            { type: 'string',  description: 'Optional git branch (default main)' },
        app_root:          { type: 'string',  description: 'Monorepo only: path from the repository root to the Rails app (e.g. alfaaz-rails). Omit when the app is the repo root.' },
        notes:             { type: 'string',  description: 'Optional free-form deploy notes' },
        organization_slug: { type: 'string',  description: 'Optional org slug; defaults to the actor\'s first org' },
        organization_id:   { type: 'integer', description: 'Optional org id (overrides organization_slug)' }
      },
      required: [ 'name', 'repository_url', 'deploy_method' ]
    }
  }.freeze

  def initialize(user:)
    @user = user
  end

  def call(input)
    org, error = resolve_organization(input)
    return Result.fail(error) if error

    return Result.fail(App::KAMAL_UNAVAILABLE) if input['deploy_method'] == 'kamal' && !org.control_plane_execution_allowed?

    server =
      if input['server_id'].present?
        org.servers.find_by(id: input['server_id'])
      elsif input['server_name'].present?
        org.servers.find_by(name: input['server_name'])
      end
    if (input['server_id'].present? || input['server_name'].present?) && server.nil?
      return Result.fail("Server not found: #{input['server_id'] || input['server_name']}")
    end

    app = org.apps.new(
      name:           input['name'],
      repository_url: input['repository_url'],
      deploy_method:  input['deploy_method'],
      server:         server,
      domain:         input['domain'].presence,
      port:           input['port'].presence,
      branch:         input['branch'].presence || 'main',
      app_root:       input['app_root'].presence,
      notes:          input['notes'].presence,
      # Only what was given, so that the type's defaults apply to the rest.
      **input.slice('app_type', 'health_check_path', 'dockerfile_path', 'migrates', 'migrate_command').compact
    )

    return Result.fail(app.errors.full_messages.join(', ')) unless app.save

    Result.ok({
      id:             app.id,
      name:           app.name,
      slug:           app.slug,
      app_type:       app.app_type,
      deploy_method:  app.deploy_method,
      health_check_path: app.health_check_path,
      migrates:       app.migrates,
      domain:         app.domain,
      port:           app.port,
      branch:         app.branch,
      app_root:       app.app_root,
      notes:          app.notes,
      server:         server&.name,
      message:        "App #{app.name} created in #{org.name}.",
      _organization:  org
    })
  end
end
