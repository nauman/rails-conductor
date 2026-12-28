class ProvisionDatabaseTool
  include OrgResolvable

  DEFINITION = {
    name: 'provision_database',
    description: 'Provision a Postgres database (role + database + password). With app_id alone the app gets one on its server: on the shared cluster there, or else a Postgres of its own that Conductor starts (call again to see its status). With a cluster, creates it there, and returns its connection URL unless an app got it.',
    input_schema: {
      type: 'object',
      properties: {
        cluster_id:        { type: 'integer', description: 'Cluster id to provision on (or use cluster_name)' },
        cluster_name:      { type: 'string',  description: 'Cluster name to provision on (or use cluster_id)' },
        name:              { type: 'string',  description: 'Database name. OMIT IT and pass app_id to follow the convention: <app>_production with a matching role. Pass it only to CREATE a database under a different name — this always runs CREATE ROLE + CREATE DATABASE and fails if either already exists; it does not adopt.' },
        username:          { type: 'string',  description: 'Optional role name. With app_id and no name, defaults to the app convention; with an explicit name, defaults to that name (the role follows the database being created, not the app).' },
        app_id:            { type: 'integer', description: 'Optional app id to link the database to' },
        retry:             { type: 'boolean', description: 'Try again after setting up the app\'s own Postgres failed' },
        organization_slug: { type: 'string',  description: 'Optional org slug; defaults to the actor\'s first org' },
        organization_id:   { type: 'integer', description: 'Optional org id (overrides organization_slug)' }
      },
      required: []
    }
  }.freeze

  def initialize(user:)
    @user = user
  end

  def call(input)
    org, error = resolve_organization(input)
    return Result.fail(error) if error

    app = org.apps.find_by(id: input['app_id']) if input['app_id'].present?
    return Result.fail("App not found: #{input['app_id']}") if input['app_id'].present? && app.nil?

    named = input['cluster_id'].present? || input['cluster_name'].present?
    return own_postgres(app, org, retry_asked: input['retry']) if !named && app && input['name'].blank? && app.shared_cluster.nil?

    cluster =
      if input['cluster_id'].present?
        org.database_clusters.find_by(id: input['cluster_id'])
      elsif input['cluster_name'].present?
        org.database_clusters.find_by(name: input['cluster_name'])
      else
        app&.shared_cluster
      end
    unless cluster
      return Result.fail("Cluster not found: #{input['cluster_id'] || input['cluster_name']}") if named

      return Result.fail('Provide app_id to give an app a database, or a cluster_id/cluster_name to create one on.')
    end

    # THE CONVENTION HAS TO LIVE HERE, not only in the schema text. This tool is the
    # path an agent takes to give a brand-new app its database, so passing `name`
    # straight through meant the caller most likely to have no name to pass was the
    # one with no default — and a nil name reached CREATE DATABASE as a validation
    # error rather than a database.
    name     = input['name'].presence || app&.database_name
    username = input['username'].presence || (input['name'].blank? ? app&.database_username : nil)

    unless name
      return Result.fail(
        'Provide app_id to follow the naming convention (<app>_production with a ' \
        'matching role), or name to create one under a different name.'
      )
    end

    database = cluster.provision_database!(name: name, username: username, app: app,
                                           companions: app&.rails? ? Database::RAILS_COMPANIONS : [])
    set = database.set_urls_on_app!

    Result.ok({
      id:            database.id,
      name:          database.name,
      username:      database.username,
      status:        database.status,
      # An app that got it needs nobody to carry it, and a conversation keeps what it saw.
      database_url:  (database.database_url if set.empty?),
      app_id:        database.app_id,
      env_set:       set,
      message:       "Database #{database.name} provisioned on #{cluster.name}." +
                     (set.any? ? " #{app.name} gets #{set.to_sentence} at its next deploy." : ""),
      _organization: org
    }.compact)
  rescue PostgresClusterClient::Error, ActiveRecord::RecordInvalid => e
    Result.fail("Could not provision database: #{e.message}")
  end

  private

  # No URL in the answer: the app gets it at deploy, and a password in a conversation
  # stays there.
  def own_postgres(app, org, retry_asked:)
    own = AppPostgres.new(app)
    current = app.databases.order(:id).last
    unless current&.active?
      refusal = own.refusal
      return Result.fail(refusal) if refusal
      return Result.fail("Setting up Postgres for #{app.name} failed: #{current.detail}. Call again with retry=true.") \
        if current&.status == 'error' && !retry_asked
    end

    database = own.start!
    Result.ok({
      id: database.id, name: database.name, username: database.username, status: database.status, app_id: app.id,
      also_created: database.companion_names, env_set: app.derived_database_urls.keys,
      message: if database.active?
                 "#{app.name} has its database. Its next deploy gets #{app.derived_database_urls.keys.to_sentence}; there is nothing to copy."
               else
                 "Starting Postgres for #{app.name} on #{app.server.name}. Call this again in a minute to see whether it is ready."
               end,
      _organization: org
    })
  end
end
