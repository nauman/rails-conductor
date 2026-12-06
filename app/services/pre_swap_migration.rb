require "shellwords"
require "tmpdir"

# Runs an app's own migration command from the NEW release image, on the app's
# server, BEFORE traffic moves — and stops the deploy if it fails.
#
# Why this exists. The post-deploy gate (db:migrate + abort_if_pending inside the
# live container) cannot serve an app whose runtime database role is not allowed
# to change the schema: it runs as that role, and on the kamal path it runs after
# the swap. The workaround was a laptop tunnelling to the database with secrets
# pulled from a vault by hand. Running inside the OLD container is no better — it
# has neither the new migration files nor the migrator credentials.
#
# What it does:
#   1. `docker pull` the release image onto the app's server (DOCKER_HOST=ssh://).
#   2. `docker run --rm` a one-off container of it — no published port, so it
#      cannot collide with the incumbent — on the app's docker network, with the
#      app's configured command as the container's arguments.
#   3. Record the command, image, exit code and (scrubbed) output on the
#      deployment, and return whether it succeeded.
#
# HOW SECRETS TRAVEL. The env goes in a 0600 file in a private temp dir on the
# control machine, handed to the LOCAL docker CLI as --env-file. The CLI reads it
# and sends the values to the remote daemon in the container-create request, so
# no value is ever on an argv (local or remote), in a remote shell command, or on
# the server's disk. The file is removed whether the migration passes or fails.
#
# The env is the release's runtime env plus the app's migration-only keys
# (App#migration_env). Migration-only keys reach this container and nothing that
# serves traffic.
class PreSwapMigration
  # Enough to show why a migration failed without storing a novel.
  OUTPUT_LIMIT = 8_000
  REDACTED = "[REDACTED]".freeze
  # A secret shorter than this cannot be scrubbed by value without mangling
  # ordinary output (a 2-char "password" would redact every occurrence of it).
  MIN_SCRUBBABLE = 4

  # client_env: extra environment for the LOCAL docker CLI (HOME, so it reads the
  # same registry login kamal just used). Never the container's env.
  def initialize(app, deployment, image:, server: app.server, shell: LocalShell.new, log: nil, client_env: {})
    @app = app
    @client_env = client_env.to_h
    @deployment = deployment
    @image = image
    @server = server
    @shell = shell
    @log = log || ->(_line) {}
  end

  # The command words, or nil when the app has not configured one.
  def command
    raw = @app.migrate_command.to_s.strip
    raw.empty? ? nil : Shellwords.split(raw)
  end

  def run
    started = Time.current
    say "=== pre-swap migration: #{@app.migrate_command} (one-off container of #{@image}, before traffic moves) ==="
    env = migration_env
    if (bad = env.find { |_key, value| value.to_s.match?(/[\r\n]/) })
      return finish(started, exit_code: nil, status: "failed",
                    output: "#{bad.first} contains a newline, which docker's --env-file cannot carry — it would " \
                            "deliver only the first line. Store it single-line (base64 it and decode in the " \
                            "app). Nothing was run.")
    end

    pull = @shell.run("docker", "pull", @image, env: docker_env) { |line| say(line) }
    unless pull.success?
      return finish(started, exit_code: pull.exit_code, status: "failed",
                    output: "could not pull #{@image} onto #{@server&.name}: #{scrub(pull.output.to_s)}")
    end

    buffer = +""
    result = with_env_file(env) do |path|
      @shell.run(*run_argv(path), env: docker_env) do |line|
        clean = scrub(line)
        buffer << clean << "\n"
        say(clean)
      end
    end
    finish(started, exit_code: result.exit_code, status: result.success? ? "succeeded" : "failed",
           output: buffer)
  end

  private

  def run_argv(env_file)
    argv = %w[docker run --rm]
    argv += [ "--network", @app.deploy_network ] if @app.deploy_network.present?
    argv += [ "--env-file", env_file, @image, *command ]
    argv
  end

  # DOCKER_HOST (plus HOME from the caller): the docker CLI's own environment is not the container's,
  # and nothing secret belongs here.
  def docker_env
    @client_env.merge("DOCKER_HOST" => "ssh://#{@server.ssh_user_or_default}@#{@server.ip_address}")
  end

  def migration_env
    env = @app.migration_env
    env["RAILS_ENV"] ||= "production"
    env
  end

  def with_env_file(env)
    Dir.mktmpdir("conductor-migrate-") do |dir|
      File.chmod(0o700, dir)
      path = File.join(dir, "env")
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |f|
        env.each { |key, value| f.write("#{key}=#{value}\n") }
      end
      yield path
    end
  end

  def finish(started, exit_code:, status:, output:)
    record = {
      "command" => @app.migrate_command, "image" => @image, "server" => @server&.name,
      "status" => status, "exit_code" => exit_code,
      "output" => scrub(output.to_s).last(OUTPUT_LIMIT),
      "started_at" => started.iso8601, "finished_at" => Time.current.iso8601
    }
    @deployment.update!(migration: record)
    say(status == "succeeded" ? "pre-swap migration succeeded" : "pre-swap migration FAILED (exit #{exit_code.inspect})")
    status == "succeeded"
  end

  def say(line) = @log.call(scrub(line.to_s))

  # By VALUE as well as by KEY=value: a migration that fails prints its connection
  # string in an error message, and no key is attached to it there.
  def scrub(text)
    out = SecretScrubber.new(@app).scrub(text.to_s)
    secret_values.each { |value| out = out.gsub(value, REDACTED) }
    out
  end

  def secret_values
    @secret_values ||= begin
      keys = @app.deploy_secret_keys.to_set + @app.migration_env_variables.map(&:key)
      @app.migration_env.select { |key, value| keys.include?(key) && value.to_s.length >= MIN_SCRUBBABLE }
          .values.map(&:to_s).sort_by { |v| -v.length }
    end
  end
end
