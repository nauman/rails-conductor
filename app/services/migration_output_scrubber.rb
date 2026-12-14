require "shellwords"

# Redacts a migration's secrets from anything Conductor stores or shows: the deploy
# log, deployment.migration, and the recorded command itself.
#
# By VALUE as well as by KEY=value. A failing migration prints its connection
# string on a line of its own, with no key attached, and SecretScrubber — which
# matches assignments — cannot see it there. The values are the ones the migration
# actually received, resolved for the server it runs on (a transfer target's
# derived DATABASE_URL included).
class MigrationOutputScrubber
  REDACTED = "[REDACTED]".freeze
  # Shorter values cannot be scrubbed by value without mangling ordinary output.
  MIN_SCRUBBABLE = 4

  def initialize(app, server: app.server)
    @app = app
    @server = server
  end

  def scrub(text)
    out = SecretScrubber.new(@app).scrub(text.to_s)
    secret_values.each { |value| out = out.gsub(value, REDACTED) }
    out
  end

  # The command as it may be SHOWN or RECORDED: split into the words the container
  # actually receives, each scrubbed. Scrubbing the raw string misses a secret
  # spelled with shell escapes (release\$token42 decodes to release$token42).
  def command(raw)
    Shellwords.split(raw.to_s).map { |word| scrub(word) }.join(" ")
  rescue ArgumentError
    REDACTED
  end

  private

  def secret_values
    @secret_values ||= begin
      keys = @app.deploy_secret_keys(server: @server).to_set + @app.migration_env_variables.map(&:key)
      @app.migration_env(server: @server)
          .select { |key, value| keys.include?(key) && value.to_s.length >= MIN_SCRUBBABLE }
          .values.map(&:to_s).uniq.sort_by { |v| -v.length }
    end
  end
end
