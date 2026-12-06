require "test_helper"
require "tmpdir"

# The pre-swap migration runs the app's own migration command from the NEW image,
# on the app's server, before traffic moves — with migration-only credentials that
# the running app never holds.
#
# These tests RUN it, through LocalShell, against a fake `docker` on PATH that
# records exactly what it was handed: its argv, and the contents of any --env-file
# it was pointed at. Asserting the command string would pass for a secret on argv
# just as happily as for one in a file; only running it tells them apart.
class PreSwapMigrationTest < ActiveSupport::TestCase
  FAKE_DOCKER = <<~SH
    #!/bin/sh
    # Record argv one per line, then the env-file it was given (if any), then exit
    # with whatever the test asked for — or fail the `run` only, never the `pull`.
    rec="$FAKE_DOCKER_DIR/calls"
    printf '%s\\n' "--- call" >> "$rec"
    for a in "$@"; do printf 'ARG %s\\n' "$a" >> "$rec"; done
    printf 'DOCKER_HOST %s\\n' "$DOCKER_HOST" >> "$rec"
    prev=""
    for a in "$@"; do
      if [ "$prev" = "--env-file" ]; then
        printf 'ENVFILE %s\\n' "$a" >> "$rec"
        cat "$a" >> "$FAKE_DOCKER_DIR/envfile"
        ls -l "$a" | cut -c1-10 >> "$FAKE_DOCKER_DIR/envfile_mode"
      fi
      prev="$a"
    done
    if [ "$1" = "run" ]; then
      echo "migrating as $MIGRATOR_DATABASE_URL"
      echo "connected to postgres://owner:s3cretpw@db/app"
      exit "${FAKE_DOCKER_RUN_EXIT:-0}"
    fi
    exit 0
  SH

  setup do
    user = User.create!(email: "psm@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "192.0.2.10", ssh_user: "deploy")
    @app = @org.apps.create!(name: "Appone", slug: "appone", server: @server, deploy_method: "kamal",
                             migrate_command: "bin/migrate --verbose")
    @app.env_variables.create!(key: "RAILS_MASTER_KEY", value: "masterkey123", secret: true)
    @app.env_variables.create!(key: "APP_HOST", value: "app.example.com")
    @app.migration_env_variables.create!(key: "MIGRATOR_DATABASE_URL", value: "postgres://owner:s3cretpw@db/app")
    @deployment = @app.deployments.create!
    @dir = Dir.mktmpdir("fake-docker")
    File.write(File.join(@dir, "docker"), FAKE_DOCKER)
    File.chmod(0o755, File.join(@dir, "docker"))
    @lines = []
  end

  teardown { FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir) }

  def run_migration(exit_code: 0)
    env = { "PATH" => "#{@dir}:#{ENV['PATH']}", "FAKE_DOCKER_DIR" => @dir,
            "FAKE_DOCKER_RUN_EXIT" => exit_code.to_s }
    shell = LocalShell.new
    stub_shell = Object.new
    stub_shell.define_singleton_method(:run) { |*cmd, chdir: nil, env: {}, &blk| shell.run(*cmd, chdir: chdir, env: env.merge(env_extra), &blk) }
    stub_shell.define_singleton_method(:env_extra) { env }
    PreSwapMigration.new(@app, @deployment, image: "registry.example.com/acme/appone:abc123",
                         shell: stub_shell, log: ->(line) { @lines << line }).run
  end

  def calls = File.read(File.join(@dir, "calls"))
  def args = calls.lines.grep(/\AARG /).map { |l| l.delete_prefix("ARG ").chomp }

  test "runs the configured command from the new image on the app's server, network and all" do
    assert run_migration
    assert_includes calls, "DOCKER_HOST ssh://deploy@192.0.2.10"
    assert_includes args, "pull"
    run_args = calls.split("--- call").last.lines.grep(/\AARG /).map { |l| l.delete_prefix("ARG ").chomp }
    assert_equal %w[run --rm], run_args.first(2)
    assert_equal "kamal", run_args[run_args.index("--network") + 1]
    assert_equal [ "registry.example.com/acme/appone:abc123", "bin/migrate", "--verbose" ], run_args.last(3)
  end

  test "secrets reach the container through a private env file, never argv" do
    run_migration

    refute_includes calls.lines.grep(/\AARG /).join, "s3cretpw"
    refute_includes calls.lines.grep(/\AARG /).join, "masterkey123"
    envfile = File.read(File.join(@dir, "envfile"))
    assert_includes envfile, "MIGRATOR_DATABASE_URL=postgres://owner:s3cretpw@db/app\n"
    assert_includes envfile, "RAILS_MASTER_KEY=masterkey123\n"
    assert_includes envfile, "APP_HOST=app.example.com\n"
    assert_equal "-rw-------", File.read(File.join(@dir, "envfile_mode")).strip
  end

  test "the env file is gone afterwards, whether the migration passed or failed" do
    run_migration(exit_code: 1)

    path = calls[/^ENVFILE (.+)$/, 1]
    assert path.present?
    refute File.exist?(path), "the env file outlived the migration"
  end

  test "records command, image, exit code and scrubbed output on the deployment" do
    assert run_migration

    record = @deployment.reload.migration
    assert_equal "succeeded", record["status"]
    assert_equal 0, record["exit_code"]
    assert_equal "bin/migrate --verbose", record["command"]
    assert_equal "registry.example.com/acme/appone:abc123", record["image"]
    assert_includes record["output"], "migrating as"
    refute_includes record["output"], "s3cretpw"
    refute_includes @lines.join("\n"), "s3cretpw"
    refute_includes @deployment.log.to_s, "s3cretpw"
  end

  test "a failing migration reports failure with its exit code" do
    refute run_migration(exit_code: 3)

    record = @deployment.reload.migration
    assert_equal "failed", record["status"]
    assert_equal 3, record["exit_code"]
  end

  test "a multiline secret is refused before anything runs, naming the key and not the value" do
    @app.migration_env_variables.create!(key: "MIGRATOR_CERT", value: "line1\nline2")

    refute run_migration

    refute File.exist?(File.join(@dir, "calls")), "docker ran despite an uncarriable value"
    record = @deployment.reload.migration
    assert_equal "failed", record["status"]
    assert_includes record["output"], "MIGRATOR_CERT"
    refute_includes record["output"], "line2"
  end

  test "an app with no migrate command is not this step's business" do
    @app.update!(migrate_command: nil)

    assert_nil PreSwapMigration.new(@app, @deployment, image: "x:y").command
  end

  test "a malformed command is rejected when it is saved, not at deploy time" do
    @app.migrate_command = "bin/migrate 'unterminated"
    refute @app.valid?
    @app.migrate_command = "bin/migrate\nrm -rf /"
    refute @app.valid?
  end

  # Audit finding: during a transfer the migration runs on the TARGET box, so the
  # derived database URL must be the target's — migrating the source and exiting
  # zero would let the swap go ahead against an unmigrated target.
  test "the env is resolved for the server the migration runs on, not the app's home server" do
    target = @org.servers.create!(name: "target", status: "online", ip_address: "192.0.2.20", ssh_user: "deploy")
    seen = nil
    @app.define_singleton_method(:migration_env) { |server: self.server| seen = server; {} }
    shell = Object.new
    shell.define_singleton_method(:run) { |*_cmd, **_opts| LocalShell::Result.new(success: true, exit_code: 0, output: "") }

    PreSwapMigration.new(@app, @deployment, image: "x:y", server: target, shell: shell).run

    assert_equal target, seen
  end

  # Audit finding: a daemon that forwards container logs would ship raw migration
  # output (a failing connection string) before Conductor scrubs anything.
  test "the one-off container logs nowhere but the attached stream" do
    run_migration

    run_args = calls.split("--- call").last.lines.grep(/\AARG /).map { |l| l.delete_prefix("ARG ").chomp }
    assert_equal "none", run_args[run_args.index("--log-driver") + 1]
  end

  test "a secret value pasted into the command itself is refused at save" do
    @app.migrate_command = "bin/migrate postgres://owner:s3cretpw@db/app"

    refute @app.valid?
    assert_match(/secret/, @app.errors[:migrate_command].join)
  end

  # Audit round 2: the save-time check must not make an unrelated save fail when a
  # secret is rotated to a value the command happens to contain — and the command
  # is scrubbed wherever it is recorded, which covers that collision.
  test "rotating a secret never makes an unrelated app save fail, and the record scrubs the command" do
    @app.update_columns(migrate_command: "bin/migrate --tenant acme-tenant-77")
    @app.migration_env_variables.create!(key: "MIGRATOR_TENANT", value: "acme-tenant-77")

    assert @app.reload.update(status: "running"), @app.errors.full_messages.inspect
    run_migration
    refute_includes @deployment.reload.migration["command"], "acme-tenant-77"
  end
end
