require "test_helper"
require "tmpdir"

# A kamal app with a migrate_command builds its release FIRST, migrates from that
# image, and only then lets kamal swap traffic — so a failed migration leaves the
# running release untouched instead of serving code against an unmigrated schema.
class KamalDeployerPreSwapMigrationTest < ActiveSupport::TestCase
  KAMAL_CONFIG = <<~YAML
    ---
    :roles:
    - web
    :version: abc123
    :repository: registry.example.com/acme/appone
    :absolute_image: registry.example.com/acme/appone:abc123
  YAML

  # Every command succeeds; `kamal config` answers with a real config; and the
  # docker `run` (the migration) can be made to fail on demand.
  class Shell
    attr_reader :runs
    def initialize(fail_migration: false, config: KAMAL_CONFIG)
      @fail_migration = fail_migration
      @config = config
      @runs = []
    end

    def run(*command, chdir: nil, env: {})
      @runs << { command: command, chdir: chdir, env: env }
      text = command.join(" ")
      output = text.include?("kamal config") ? @config.to_s : "out"
      ok = !(@fail_migration && command.first(2) == %w[docker run])
      yield "out" if block_given?
      LocalShell::Result.new(success: ok, exit_code: ok ? 0 : 7, output: output)
    end

    def lines = runs.map { |r| r[:command].join(" ") }
  end

  class FakeSsh
    def execute_with_status(_command) = { success: true, exit_code: 0, output: "", stderr: "" }
  end

  setup do
    @workspace = Dir.mktmpdir("kamal-psm")
    ENV["KAMAL_WORKSPACE"] = @workspace
    @ssh_root = Dir.mktmpdir("kamal-psm-ssh")
    ENV["CONDUCTOR_SSH_HOME"] = @ssh_root
    user = User.create!(email: "kpsm@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "10.0.0.9", ssh_key: @key, ssh_user: "deploy")
    @app = @org.apps.create!(name: "Appone", slug: "appone", server: @server, deploy_method: "kamal",
                             repository_url: "https://github.com/acme/appone.git", branch: "main",
                             domain: "appone.example.com", migrate_command: "bin/migrate")
    @app.migration_env_variables.create!(key: "MIGRATOR_DATABASE_URL", value: "postgres://owner:pw9876@db/app")
    @deployment = @app.deployments.create!(user: user)
  end

  teardown do
    ENV.delete("KAMAL_WORKSPACE")
    ENV.delete("CONDUCTOR_SSH_HOME")
    FileUtils.remove_entry(@workspace) if Dir.exist?(@workspace)
    FileUtils.remove_entry(@ssh_root) if Dir.exist?(@ssh_root)
  end

  def deploy(shell)
    KamalDeployer.new(@app, @deployment, shell: shell, ssh: FakeSsh.new, allow_self_deploy: true).tap(&:deploy!)
  end

  test "builds, migrates from the new image, THEN deploys the prebuilt release" do
    shell = Shell.new
    deploy(shell)

    lines = shell.lines
    build = lines.index { |c| c.include?("kamal build push") }
    migrate = lines.index { |c| c.start_with?("docker run") }
    swap = lines.index { |c| c.include?("kamal deploy --skip-push") }
    assert build && migrate && swap, lines.inspect
    assert build < migrate, "the image must exist before it can migrate"
    assert migrate < swap, "the migration must finish before traffic moves"
    assert_includes lines[migrate], "registry.example.com/acme/appone:abc123 bin/migrate"
    refute(lines.any? { |c| c.include?("kamal deploy") && !c.include?("--skip-push") },
           "a plain kamal deploy would rebuild and skip the gate")
    assert_equal "succeeded", @deployment.reload.status
    assert_equal "succeeded", @deployment.migration["status"]
  end

  test "a failed migration stops the deploy before the swap, with the exit code recorded" do
    shell = Shell.new(fail_migration: true)
    deploy(shell)

    refute(shell.lines.any? { |c| c.include?("kamal deploy") }, "traffic moved after a failed migration")
    assert_equal "failed", @deployment.reload.status
    assert_equal "app_code", @deployment.cause_class
    assert_equal 7, @deployment.migration["exit_code"]
    assert_match(/traffic never moved/, @deployment.failure_reason)
  end

  test "an unresolvable release image stops the deploy rather than migrating something else" do
    deploy(Shell.new(config: "not yaml: [:"))

    assert_equal "failed", @deployment.reload.status
    assert_match(/release image/, @deployment.failure_reason)
  end

  test "the post-deploy gate stays as the check, but does not re-run db:migrate as the runtime role" do
    shell = Shell.new
    deploy(shell)

    assert(shell.lines.any? { |c| c.include?("db:abort_if_pending_migrations") }, "the gate is the check")
    refute(shell.lines.any? { |c| c.include?("app exec") && c.include?("db:migrate") && !c.include?("abort_if") },
           "db:migrate in the live container runs as the runtime role, which cannot change the schema")
  end

  test "secrets never appear in any command line" do
    shell = Shell.new
    deploy(shell)

    refute_includes shell.lines.join("\n"), "pw9876"
    refute_includes @deployment.reload.log.to_s, "pw9876"
  end

  test "an app without a migrate_command keeps today's path exactly" do
    @app.update!(migrate_command: nil)
    shell = Shell.new
    deploy(shell)

    refute(shell.lines.any? { |c| c.start_with?("docker run") })
    assert(shell.lines.any? { |c| c.include?("kamal deploy") && !c.include?("--skip-push") })
    assert(shell.lines.any? { |c| c.include?("app exec --reuse") && c.include?("db:migrate") && !c.include?("abort_if") })
    assert_nil @deployment.reload.migration
  end
end
