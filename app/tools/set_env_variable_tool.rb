class SetEnvVariableTool
  include ActorScoped

  include OrgResolvable

  DEFINITION = {
    name: 'set_env_variable',
    description: 'Set (create or update) an environment variable on an app.',
    input_schema: {
      type: 'object',
      properties: {
        app_id:   { type: 'integer', description: 'App id (or use app_name)' },
        app_name: { type: 'string',  description: 'App name (or use app_id)' },
        key:      { type: 'string',  description: 'Variable name (UPPER_SNAKE_CASE)' },
        value:    { type: 'string',  description: 'Variable value' },
        secret:   { type: 'boolean', description: 'Optional: mark the value as a secret (masked in the UI)' },
        scope:    { type: 'string',  enum: %w[runtime migration], description: "Optional: 'migration' = given only to the pre-swap migration, never the running app (always secret). Default 'runtime'." }
      },
      required: [ 'key', 'value' ]
    }
  }.freeze

  def initialize(user:)
    @user = user
  end

  def call(input)
    app = find_app(input)
    return Result.fail("App not found: #{input['app_id'] || input['app_name']}") unless app

    scope = input['scope'].presence || EnvVariable::RUNTIME
    return Result.fail("scope must be one of: #{EnvVariable::SCOPES.join(', ')}") unless EnvVariable::SCOPES.include?(scope)

    vars = scope == EnvVariable::MIGRATION ? app.migration_env_variables : app.env_variables
    var = vars.find_or_initialize_by(key: input['key'])
    var.value = input['value']
    var.secret = input['secret'] if input.key?('secret')

    return Result.fail(var.errors.full_messages.join(', ')) unless var.save

    org = app.organization || resolve_organization(input).first

    Result.ok({
      id:            var.id,
      app_id:        app.id,
      app:           app.name,
      key:           var.key,
      secret:        var.secret,
      scope:         var.scope,
      message:       "#{var.migration? ? 'Migration-only secret' : 'Environment variable'} #{var.key} set on #{app.name}.",
      _organization: org
    })
  end

  private

end
