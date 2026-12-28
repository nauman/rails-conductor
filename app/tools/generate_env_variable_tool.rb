# A secret nobody needs to know: made here, stored encrypted, never returned. Asking a
# person or an agent for one puts it in a conversation, or in a shell's history, first.
class GenerateEnvVariableTool
  include ActorScoped
  include OrgResolvable

  # base64 is what a program asking for a key of exactly N bytes expects; hex is safe
  # inside a URL, which is where a database password ends up.
  FORMATS = { "hex" => ->(bytes) { SecureRandom.hex(bytes) }, "base64" => ->(bytes) { SecureRandom.base64(bytes) } }.freeze
  DEFAULT_BYTES = 32
  BYTES = (16..64)

  DEFINITION = {
    name: "generate_env_variable",
    description: "Make a random secret inside Conductor and store it as a secret environment variable on an app. The value is never returned.",
    input_schema: {
      type: "object",
      properties: {
        app_id:   { type: "integer", description: "App id (or use app_name)" },
        app_name: { type: "string",  description: "App name (or use app_id)" },
        key:      { type: "string",  description: "Variable name (UPPER_SNAKE_CASE)" },
        format:   { type: "string",  enum: FORMATS.keys, description: "hex (default) or base64" },
        bytes:    { type: "integer", description: "Random bytes, 16 to 64 (default 32)" },
        replace:  { type: "boolean", description: "Needed to change a variable that is already set" }
      },
      required: [ "key" ]
    }
  }.freeze

  def initialize(user:)
    @user = user
  end

  def call(input)
    app = find_app(input)
    return Result.fail("App not found: #{input['app_id'] || input['app_name']}") unless app

    format = input["format"].presence || "hex"
    return Result.fail("format must be one of: #{FORMATS.keys.join(', ')}") unless FORMATS.key?(format)

    bytes = input.key?("bytes") ? Integer(input["bytes"], exception: false) : DEFAULT_BYTES
    return Result.fail("bytes must be between #{BYTES.min} and #{BYTES.max}") unless BYTES.cover?(bytes)

    # Any scope: a key is one row per app. Losing the only copy of an encryption key
    # loses what it encrypted, so an existing value is never replaced in passing.
    var = EnvVariable.find_by(app_id: app.id, key: input["key"].to_s)
    if var && input["replace"] != true
      return Result.fail("#{var.key} is already set on #{app.name} and was left alone. Pass replace: true to make a new value; the old one cannot be brought back.")
    end

    var ||= app.env_variables.new(key: input["key"].to_s)
    replaced = var.persisted?
    var.assign_attributes(value: FORMATS.fetch(format).call(bytes), secret: true)
    return Result.fail(var.errors.full_messages.join(", ")) unless var.save

    Result.ok({
      app_id: app.id, app: app.name, key: var.key, secret: true, scope: var.scope, format: format, bytes: bytes, replaced: replaced,
      message: "#{var.key} was #{replaced ? 'replaced with' : 'set to'} a new random secret on #{app.name}. " \
               "The app gets it at its next deploy; the value is not shown.",
      _organization: app.organization || resolve_organization(input).first
    })
  end
end
