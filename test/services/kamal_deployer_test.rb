require "test_helper"
require "tmpdir"

class KamalDeployerTest < ActiveSupport::TestCase
  # Records local commands and returns a canned result.
  class FakeShell
    attr_reader :runs
    def initialize(success: true)
      @success = success
      @runs = []
    end

    def run(*command, chdir: nil, env: {})
      @runs << { command: command, chdir: chdir, env: env }
      yield "…output…" if block_given?
      LocalShell::Result.new(success: @success, exit_code: @success ? 0 : 1, output: "out")
    end
  end

  # Succeeds for every command except those containing a given substring.
  class FailOnShell
    attr_reader :runs
    def initialize(fail_substring)
      @fail = fail_substring
      @runs = []
    end

    def run(*command, chdir: nil, env: {})
      @runs << { command: command, chdir: chdir, env: env }
      yield "out" if block_given?
      ok = !command.last.to_s.include?(@fail)
      LocalShell::Result.new(success: ok, exit_code: ok ? 0 : 1, output: "out")
    end
  end

  # Kamal 2.10.1 can return zero from rollback even when the requested release
  # was unavailable. Model that false success, then fail the exact-version
  # `app exec --reuse` postcondition that should catch it.
  class MissingRollbackReleaseShell < FakeShell
    def run(*command, chdir: nil, env: {})
      result = super
      return result unless command.last.to_s.include?("app exec")

      LocalShell::Result.new(success: false, exit_code: 1, output: "container not found")
    end
  end

  # Records commands sent to the TARGET box and returns canned output.
  class FakeSsh
    attr_reader :commands
    def initialize(output: "") = (@output = output; @commands = [])

    def execute_with_status(command)
      @commands << command
      output = if command.include?("systemctl --user is-active") || command.include?("ss -ltnH")
        ""
      else
        @output
      end
      { success: true, exit_code: 0, output:, stderr: "" }
    end
  end

  setup do
    @workspace = Dir.mktmpdir("kamal-test")
    ENV["KAMAL_WORKSPACE"] = @workspace
    # Redirect the deployer's ~/.ssh writes into a tmp dir so tests never touch
    # the real ~/.ssh. (ssh resolves ~ from passwd; the deployer writes there.)
    @ssh_root = Dir.mktmpdir("kamal-sshhome")
    ENV["CONDUCTOR_SSH_HOME"] = @ssh_root
    user = User.create!(email: "kd@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "10.0.0.9", ssh_key: @key, ssh_user: "deploy")
    @app = @org.apps.create!(name: "Appone", slug: "appone", server: @server, deploy_method: "kamal",
                             repository_url: "https://github.com/pavelabs/appone.git", branch: "main", domain: "appone.example.com")
    @app.env_variables.create!(key: "SECRET_KEY_BASE", value: "skb_xyz")
    @deployment = @app.deployments.create!(user: user)
  end

  teardown do
    ENV.delete("KAMAL_WORKSPACE")
    ENV.delete("CONDUCTOR_SSH_HOME")
    FileUtils.remove_entry(@workspace) if @workspace && Dir.exist?(@workspace)
    FileUtils.remove_entry(@ssh_root) if @ssh_root && Dir.exist?(@ssh_root)
  end

  # allow_self_deploy mirrors the supervised override. Routine paths refuse a
  # self-managed deploy (it strands the kamal lock); these tests exercise the
  # secret-resolution and lock-recovery mechanisms, which is a separate concern.
  # ssh defaults to a fake so no unit test falls through to a live Net::SSH
  # connection: before this, the fixed-port tests "passed" only because a real
  # connection to 10.0.0.9 eventually errored and was rescued, costing the SSH
  # timeout on every run (spotted in review of PR #31).
  def deploy_with(shell, allow_self_deploy: true, ssh: FakeSsh.new, skip_caddy_cutover: false)
    deployer = KamalDeployer.new(@app, @deployment, shell: shell, ssh: ssh, allow_self_deploy: allow_self_deploy)
    return deployer.tap(&:deploy!) unless skip_caddy_cutover

    deployer.stub(:caddy_cutover, nil) { deployer.deploy! }
    deployer
  end

  def rollback_with(shell, version: "deadbeefcafe1234", ssh: FakeSsh.new)
    KamalDeployer.new(@app, @deployment, shell: shell, ssh: ssh).tap { |d| d.rollback!(version) }
  end

  def with_env(vars)
    old = vars.to_h { |k, _| [ k, ENV[k] ] }
    vars.each { |k, v| ENV[k] = v }
    yield
  ensure
    old.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  def write_checkout_file(relpath, content)
    path = File.join(@workspace, @app.slug, relpath)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def configure_caddy_fixed_port(port = 9080)
    @server.update!(edge_type: "caddy")
    @app.update!(port: port)
    write_checkout_file("config/deploy.yml", "servers:\n  web:\n    proxy: false\n")
  end

  test "runs git sync then kamal deploy locally, marks deployment succeeded" do
    shell = FakeShell.new(success: true)
    deploy_with(shell)

    cmds = shell.runs.map { |r| r[:command].last }
    assert cmds.any? { |c| c.include?("git clone") && c.include?("appone.git") }, "expected a git clone step"
    kamal_run = shell.runs.find { |r| r[:command].last.include?("kamal deploy") }
    assert kamal_run, "expected a kamal deploy step"
    assert_equal File.join(@workspace, "appone"), kamal_run[:chdir]
    assert_equal "succeeded", @deployment.reload.status
  end

  # Regression for deploy #182: a proxy-less (host-Caddy) app publishes a FIXED
  # host port, so kamal's boot-new-alongside-old roll dies with "port already
  # allocated". The host-Caddy edge plus the recorded App#port is that mode.
  test "host-Caddy app builds before stopping the incumbent and deploys the prebuilt image" do
    configure_caddy_fixed_port
    shell = FakeShell.new(success: true)
    deploy_with(shell, skip_caddy_cutover: true)

    cmds = shell.runs.map { |r| r[:command].last }
    build_idx  = cmds.index { |c| c.include?("kamal build push") }
    stop_idx   = cmds.index { |c| c.include?("kamal app stop") }
    deploy_idx = cmds.index { |c| c.include?("kamal deploy --skip-push") }
    assert build_idx, "expected the image build to finish before any live container is stopped"
    assert stop_idx, "expected a 'kamal app stop' before boot for a fixed-port app"
    assert deploy_idx, "expected a prebuilt-image deploy step"
    assert build_idx < stop_idx, "a failed build must leave the incumbent serving"
    assert stop_idx < deploy_idx, "stop must run before boot so the fixed port is free"
  end

  test "host-Caddy build failure never stops or reboots the incumbent" do
    configure_caddy_fixed_port
    shell = FailOnShell.new("kamal build push")

    deploy_with(shell, skip_caddy_cutover: true)

    cmds = shell.runs.map { |r| r[:command].last }
    assert cmds.any? { |c| c.include?("kamal build push") }, "expected the build attempt"
    refute cmds.any? { |c| c.include?("kamal app stop") }, "the incumbent must survive a failed build"
    refute cmds.any? { |c| c.include?("kamal app boot") }, "nothing was stopped, so recovery must not disturb traffic"
    refute cmds.any? { |c| c.include?("kamal deploy --skip-push") }, "a failed build must not enter the roll"
    assert_equal "failed", @deployment.reload.status
  end

  # Safety net: stopping the old container first means a failed deploy would leave
  # the app down. On a post-stop failure the deployer must best-effort reboot it
  # (this is what would have instantly restored calm.page during the blip).
  test "fixed-port deploy that fails after stop-first reboots the app so it is not left down" do
    configure_caddy_fixed_port
    shell = FailOnShell.new("kamal deploy")
    deploy_with(shell, skip_caddy_cutover: true)

    cmds = shell.runs.map { |r| r[:command].last }
    stop_idx = cmds.index { |c| c.include?("kamal app stop") }
    boot_idx = cmds.rindex { |c| c.include?("kamal app boot") }
    assert stop_idx, "expected stop-first"
    assert boot_idx, "expected a recovery 'kamal app boot' after the failed deploy"
    assert boot_idx > stop_idx, "recovery boot must run after the stop"
    assert_equal "failed", @deployment.reload.status
  end

  # Forced invariant: host-Caddy box ⟹ kamal-proxy OFF. Refuse a deploy whose
  # config doesn't explicitly disable kamal-proxy, so it can't collide on :80/:443.
  test "refuses to deploy onto a host-Caddy box when config lacks an explicit proxy: false" do
    @server.update!(edge_type: "caddy")
    @app.update!(port: 9080)
    @app.update_columns(self_describing: false) # one from before Conductor wrote the config
    write_checkout_file("config/deploy.yml", "service: appone\nservers:\n  web:\n    hosts:\n      - 10.0.0.9\n")
    shell = FakeShell.new(success: true)
    deploy_with(shell)

    assert_equal "failed", @deployment.reload.status
    assert_match(/kamal-proxy must be OFF/, @deployment.log)
    cmds = shell.runs.map { |r| r[:command].last }
    refute cmds.any? { |c| c.include?("kamal deploy") }, "must block BEFORE kamal deploy"
  end

  test "allows a proxy-less (proxy: false) app on a host-Caddy box" do
    @server.update!(edge_type: "caddy")
    @app.update!(port: 9080)
    write_checkout_file("config/deploy.yml", "servers:\n  web:\n    proxy: false\n    hosts:\n      - 10.0.0.9\n")
    shell = FakeShell.new(success: true)
    deploy_with(shell, skip_caddy_cutover: true)

    cmds = shell.runs.map { |r| r[:command].last }
    assert cmds.any? { |c| c.include?("kamal deploy") }, "proxy: false must pass the caddy-edge guard"
    assert_equal "succeeded", @deployment.reload.status
  end

  test "a Kamal Caddy deploy runs the edge postcondition after boot" do
    @server.update!(edge_type: "caddy")
    @app.update!(port: 3000)
    write_checkout_file("config/deploy.yml", "servers:\n  web:\n    proxy: false\n")
    calls = []
    verifier = Object.new
    verifier.define_singleton_method(:prepare!) { calls << :prepare }
    verifier.define_singleton_method(:reconcile!) { calls << :reconcile; { domains: [ "appone.example.com" ], upstream: "127.0.0.1:3000" } }
    deployer = KamalDeployer.new(@app, @deployment, shell: FakeShell.new, ssh: FakeSsh.new, allow_self_deploy: true)

    deployer.stub(:caddy_cutover, verifier) { deployer.deploy! }

    assert_equal [ :prepare, :reconcile ], calls
    assert_equal "succeeded", @deployment.reload.status
  end

  test "a Caddy ownership preflight failure refuses before building or stopping" do
    configure_caddy_fixed_port
    shell = FakeShell.new(success: true)
    verifier = Object.new
    verifier.define_singleton_method(:prepare!) { raise CaddyCutover::Error, "ambiguous hostname ownership" }
    deployer = KamalDeployer.new(@app, @deployment, shell: shell, ssh: FakeSsh.new, allow_self_deploy: true)

    deployer.stub(:caddy_cutover, verifier) { deployer.deploy! }

    commands = shell.runs.map { |run| run[:command].last }
    refute commands.any? { |command| command.include?("kamal build push") }
    refute commands.any? { |command| command.include?("kamal app stop") }
    assert_equal "failed", @deployment.reload.status
  end

  test "kamal-proxy app (no CADDY_PUBLISH_PORT) does NOT stop first — keeps the zero-downtime roll" do
    shell = FakeShell.new(success: true)
    deploy_with(shell)

    cmds = shell.runs.map { |r| r[:command].last }
    refute cmds.any? { |c| c.include?("kamal app stop") }, "proxy apps must keep the boot-alongside roll"
  end


  # Regression: the control container's PATH under `bash -lc` (a login shell)
  # doesn't include the bundle's bin dir, so bare `kamal` is not found — and the
  # cloned app's own bin/kamal resolves against a Gemfile whose gems were never
  # installed. Both read as "Kamal isn't installed" when it is. Invoke Conductor's
  # own bundled Kamal, with the Gemfile pinned because the working directory is
  # the app's checkout.
  test "invokes Conductor's bundled kamal, not bare kamal or the app's binstub" do
    write_checkout_file("bin/kamal", "#!/usr/bin/env ruby\n") # Rails apps ship one
    shell = FakeShell.new(success: true)
    deploy_with(shell)

    kamal_run = shell.runs.find { |r| r[:command].last.include?("kamal deploy") }
    command = kamal_run[:command].last

    assert_includes command, "BUNDLE_GEMFILE=#{Rails.root.join('Gemfile')}"
    assert_includes command, "kamal_ext/exe/kamal deploy"
    refute_includes command, "./bin/kamal", "the app's binstub can't resolve Kamal"
  end

  test "rollback! syncs config then runs kamal rollback <version>, not kamal deploy, and succeeds" do
    shell = FakeShell.new(success: true)
    rollback_with(shell, version: "abc123def456")

    cmds = shell.runs.map { |r| r[:command].last }
    rollback_run = shell.runs.find { |r| r[:command].last.include?("kamal rollback abc123def456") }
    assert rollback_run, "expected a `kamal rollback <version>` step"
    assert_equal File.join(@workspace, "appone"), rollback_run[:chdir]
    refute cmds.any? { |c| c.include?("kamal deploy") }, "rollback must not build/deploy"
    assert_equal "succeeded", @deployment.reload.status
    assert_equal "abc123def456", @deployment.reload.release_version
  end

  # Answers `kamal config` as Kamal does, and everything else with success.
  class ConfigShell < FakeShell
    def initialize(config, fails: nil) = (super(); @config, @fails = config, fails)

    def run(*command, chdir: nil, env: {})
      result = super
      return LocalShell::Result.new(success: false, exit_code: 1, output: "") if @fails && command.last.to_s.include?(@fails)
      return result unless command.last.to_s.match?(/kamal config\b/)
      raise "no shell" if @config == :crash

      LocalShell::Result.new(success: @config.present?, exit_code: @config ? 0 : 1, output: @config.to_s)
    end
  end

  def reported(service, version: "abc123") = "a warning\n---\n:version: #{version}\n:service_with_version: #{service}-#{version}\n"

  test "a deploy and a rollback note the service name that the repository's config gives the app" do
    @app.update_columns(self_describing: false)
    deploy_with(ConfigShell.new(reported("my-store")))
    assert_equal "my-store", @app.reload.kamal_service_name

    rollback_with(ConfigShell.new(reported("store_2")))
    assert_equal "store_2", @app.reload.kamal_service_name

    rollback_with(ConfigShell.new(reported("shop-v1-web", version: "v1")))
    assert_equal "shop-v1-web", @app.reload.kamal_service_name
  end

  test "a service name that cannot be read changes nothing and fails no deploy" do
    @app.update_columns(self_describing: false, kamal_service_name: "known")

    [ nil, :crash, "---\n- a list\n", "--- [broken", reported("two words"), reported(""), "---\n:service_with_version: store-abc\n", "---\n:version: other\n:service_with_version: store-abc\n" ].each do |config|
      assert deploy_with(ConfigShell.new(config)) && @deployment.reload.status == "succeeded", config.inspect
      assert_equal "known", @app.reload.kamal_service_name, config.inspect
    end
  end

  test "a note that can be neither saved nor logged leaves a successful deploy successful" do
    @app.update_columns(self_describing: false)
    deployer = KamalDeployer.new(@app, @deployment, shell: ConfigShell.new(nil), ssh: FakeSsh.new, allow_self_deploy: true)
    log = deployer.method(:log)
    deployer.define_singleton_method(:log) { |line, *rest| line.start_with?("service name") ? raise("log is down") : log.call(line, *rest) }

    assert deployer.deploy!
    assert_equal "succeeded", @deployment.reload.status
  end

  test "a failed deploy does not change the noted service name" do
    @app.update_columns(self_describing: false, kamal_service_name: "known")
    deploy_with(ConfigShell.new(reported("other"), fails: "kamal deploy"))

    assert_equal "failed", @deployment.reload.status
    assert_equal "known", @app.reload.kamal_service_name
  end

  test "rollback! fails loud when kamal rollback fails" do
    rollback_with(FailOnShell.new("kamal rollback"))
    assert_equal "failed", @deployment.reload.status
  end

  test "rollback! fails when Kamal exits zero but the requested release cannot be reused" do
    shell = MissingRollbackReleaseShell.new(success: true)
    rollback_with(shell, version: "c736669566ad")

    assert_equal "failed", @deployment.reload.status
    assert_match(/not running/i, @deployment.log.to_s)
    probe = shell.runs.find { |run| run[:command].last.include?("app exec") }
    assert_includes probe[:command].last, "--version=c736669566ad"
  end

  test "rollback! aborts before touching the host when no version is given" do
    shell = FakeShell.new(success: true)
    KamalDeployer.new(@app, @deployment, shell: shell).rollback!("")
    assert_equal "failed", @deployment.reload.status
    refute shell.runs.any? { |r| r[:command].last.to_s.include?("kamal rollback") }
  end

  test "does not run seeds unless requested, and records nothing" do
    shell = FakeShell.new(success: true)
    deploy_with(shell)
    refute shell.runs.any? { |r| r[:command].last.include?("db:seed") }, "seeds should not run by default"
    assert_equal 0, @app.seed_applications.count
  end

  test "seed_on_next_deploy runs db:seed, records a SeedApplication with a digest, and clears the flag" do
    @app.update!(seed_on_next_deploy: true)
    write_checkout_file("db/seeds.rb", "User.find_or_create_by!(email: 'a@b.co')\n")

    shell = FakeShell.new(success: true)
    deploy_with(shell)

    assert shell.runs.any? { |r| r[:command].last.include?("db:seed") }, "expected a db:seed step"
    rec = @app.seed_applications.order(:created_at).last
    assert_equal "succeeded", rec.status
    assert rec.digest.present?, "expected a db/seeds.rb digest as evidence"
    assert rec.applied_at.present?
    refute @app.reload.seed_on_next_deploy?, "the one-shot flag must be cleared"
    assert_equal "succeeded", @deployment.reload.status
  end

  test "a failed seed run is recorded as failed and fails the deploy" do
    @app.update!(seed_on_next_deploy: true)
    shell = FailOnShell.new("db:seed")
    deploy_with(shell)

    rec = @app.seed_applications.order(:created_at).last
    assert_equal "failed", rec.status
    assert_equal "failed", @deployment.reload.status
    refute @app.reload.seed_on_next_deploy?, "the flag is cleared even on failure (no loop)"
  end

  # A grandfathered app still gets the raw-value file — that is exactly what
  # `rake kamal:self_describing_audit` exists to make visible and finite.
  test "a grandfathered app generates .kamal/secrets from the app's env vars" do
    @app.update_columns(self_describing: false)
    deploy_with(FakeShell.new(success: true))

    secrets = File.read(File.join(@workspace, "appone", ".kamal", "secrets"))
    assert_includes secrets, "SECRET_KEY_BASE=skb_xyz"
  end

  test "records the checked-out commit sha on the deployment (for self-deploy reconciliation)" do
    shell = FakeShell.new(success: true)
    deploy_with(shell)

    assert shell.runs.any? { |r| r[:command].first(2) == [ "git", "-C" ] && r[:command].last == "HEAD" },
           "expected a git rev-parse HEAD step"
    assert @deployment.reload.commit_sha.present?, "expected commit_sha recorded from git rev-parse HEAD"
  end

  # Returns a chosen sha for `git ls-remote` (the pinned target) and a chosen HEAD
  # for `git rev-parse HEAD` (what actually synced) — so we can simulate drift.
  class ShaShell
    attr_reader :runs
    def initialize(target_sha:, head_sha:)
      @target_sha = target_sha
      @head_sha = head_sha
      @runs = []
    end

    def run(*command, chdir: nil, env: {})
      @runs << { command: command, chdir: chdir, env: env }
      last = command.last.to_s
      out =
        if last.include?("ls-remote") then "#{@target_sha}\trefs/heads/main"
        elsif command.first(2) == [ "git", "-C" ] && last == "HEAD" then @head_sha
        else "out"
        end
      yield out if block_given?
      LocalShell::Result.new(success: true, exit_code: 0, output: out)
    end
  end

  test "pins the ls-remote target sha and hard-resets to that exact sha (deterministic)" do
    sha = "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678"
    shell = ShaShell.new(target_sha: sha, head_sha: sha)
    deploy_with(shell)

    assert shell.runs.any? { |r| r[:command].last.to_s.include?("git ls-remote") },
           "expected an ls-remote step to resolve the target"
    assert shell.runs.any? { |r| r[:command].last.to_s.include?("reset --hard #{sha}") },
           "expected reset --hard to the pinned target sha, not a moving branch ref"
    assert_equal sha, @deployment.reload.commit_sha
    assert_equal "succeeded", @deployment.status
  end

  test "warns (advisory only) on checkout drift but does not block the deploy — avoids self-deploy retry loops" do
    target = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    drifted = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    shell = ShaShell.new(target_sha: target, head_sha: drifted)
    deploy_with(shell)

    assert_match(/drift/i, @deployment.log.to_s, "drift must be surfaced in the log")
    assert_equal "succeeded", @deployment.reload.status, "drift is advisory — must not fail/loop the deploy"
    assert shell.runs.any? { |r| r[:command].last.to_s.include?("kamal deploy") },
           "deploy proceeds after logging the drift warning"
  end

  test "fails fast with a clear message when a deploy.yml secret is missing from env vars" do
    checkout = File.join(@workspace, @app.slug)
    FileUtils.mkdir_p(File.join(checkout, "config"))
    File.write(File.join(checkout, "config", "deploy.yml"), <<~YML)
      registry:
        password:
          - KAMAL_REGISTRY_PASSWORD
      env:
        secret:
          - RAILS_MASTER_KEY
          - SECRET_KEY_BASE
    YML

    shell = FakeShell.new(success: true)
    deploy_with(shell) # @app only has SECRET_KEY_BASE

    assert_equal "failed", @deployment.reload.status
    assert_match(/KAMAL_REGISTRY_PASSWORD/, @deployment.log.to_s)
    assert_match(/RAILS_MASTER_KEY/, @deployment.log.to_s)
    assert_match(/Environment Variables/i, @deployment.log.to_s)
    refute shell.runs.any? { |r| r[:command].last.to_s.include?("kamal deploy") },
           "must not run kamal when required secrets are missing"
  end

  test "proceeds when all deploy.yml secrets are present" do
    checkout = File.join(@workspace, @app.slug)
    FileUtils.mkdir_p(File.join(checkout, "config"))
    File.write(File.join(checkout, "config", "deploy.yml"), "env:\n  secret:\n    - SECRET_KEY_BASE\n")

    shell = FakeShell.new(success: true)
    deploy_with(shell) # @app has SECRET_KEY_BASE

    assert_equal "succeeded", @deployment.reload.status
  end

  test "self-deploy materializes config/master.key from Conductor's RAILS_MASTER_KEY" do
    @app.update!(self_managed: true)
    FileUtils.mkdir_p(File.join(@workspace, @app.slug))

    with_env("RAILS_MASTER_KEY" => "abc123masterkey") do
      deploy_with(FakeShell.new(success: true))
    end

    assert_equal "abc123masterkey", File.read(File.join(@workspace, @app.slug, "config", "master.key"))
  end

  test "self-deploy preserves the committed .kamal/secrets (resolves from Conductor's env)" do
    @app.update!(self_managed: true)
    committed = "RAILS_MASTER_KEY=$(cat config/master.key)\nKAMAL_REGISTRY_PASSWORD=$KAMAL_REGISTRY_PASSWORD\n"
    write_checkout_file(".kamal/secrets", committed)

    deploy_with(FakeShell.new(success: true))

    assert_equal committed, File.read(File.join(@workspace, @app.slug, ".kamal", "secrets")),
                 "committed secrets must be preserved for a self-deploy (not overwritten)"
  end

  test "self-deploy only requires KAMAL_REGISTRY_PASSWORD; others resolve from Conductor's env" do
    @app.update!(self_managed: true)
    write_checkout_file("config/deploy.yml", <<~YML)
      registry:
        password:
          - KAMAL_REGISTRY_PASSWORD
      env:
        secret:
          - RAILS_MASTER_KEY
          - DATABASE_PASSWORD
    YML

    with_env("RAILS_MASTER_KEY" => "k", "DATABASE_PASSWORD" => "d") do
      deploy_with(FakeShell.new(success: true)) # app has no KAMAL_REGISTRY_PASSWORD
    end

    assert_equal "failed", @deployment.reload.status
    assert_match(/KAMAL_REGISTRY_PASSWORD/, @deployment.log.to_s)
    refute_match(/RAILS_MASTER_KEY/, @deployment.log.to_s)
    refute_match(/DATABASE_PASSWORD/, @deployment.log.to_s)
  end

  test "self-deploy proceeds with only KAMAL_REGISTRY_PASSWORD set + the rest in env" do
    @app.update!(self_managed: true)
    @app.env_variables.create!(key: "KAMAL_REGISTRY_PASSWORD", value: "rpw")
    write_checkout_file("config/deploy.yml", "registry:\n  password:\n    - KAMAL_REGISTRY_PASSWORD\nenv:\n  secret:\n    - RAILS_MASTER_KEY\n")

    with_env("RAILS_MASTER_KEY" => "k") do
      deploy_with(FakeShell.new(success: true))
    end

    assert_equal "succeeded", @deployment.reload.status
  end

  test "self-deploy resolves a deploy.yml secret aliased in .kamal/secrets (POSTGRES_PASSWORD=$DATABASE_PASSWORD)" do
    @app.update!(self_managed: true)
    @app.env_variables.create!(key: "KAMAL_REGISTRY_PASSWORD", value: "rpw")
    write_checkout_file("config/deploy.yml", <<~YML)
      registry:
        password:
          - KAMAL_REGISTRY_PASSWORD
      env:
        secret:
          - DATABASE_PASSWORD
      accessories:
        db:
          env:
            secret:
              - POSTGRES_PASSWORD
    YML
    # The committed secrets file aliases the accessory seed to DATABASE_PASSWORD,
    # which IS in Conductor's container env — so pre-flight must not block on it.
    write_checkout_file(".kamal/secrets", "DATABASE_PASSWORD=$DATABASE_PASSWORD\nPOSTGRES_PASSWORD=$DATABASE_PASSWORD\n")

    with_env("DATABASE_PASSWORD" => "d", "RAILS_MASTER_KEY" => "k") do
      deploy_with(FakeShell.new(success: true))
    end

    assert_equal "succeeded", @deployment.reload.status
    refute_match(/POSTGRES_PASSWORD/, @deployment.log.to_s)
  end

  # Shell where the FIRST `kamal deploy` fails with a stale-lock error, `kamal lock
  # release` succeeds, and the SECOND `kamal deploy` succeeds. All other commands ok.
  class LockedThenOkShell
    attr_reader :commands
    def initialize
      @commands = []
      @deploys = 0
    end

    def run(*command, chdir: nil, env: {})
      script = command.last.to_s
      @commands << script
      yield "…output…" if block_given?
      # `-d <destination>` now trails the verb for a self-describing app, so the
      # deploy command no longer ENDS with "kamal deploy".
      if script.match?(/kamal deploy( -d \S+)?\z/)
        @deploys += 1
        if @deploys == 1
          yield "ERROR (Kamal::Cli::LockError): Deploy lock found" if block_given?
          return LocalShell::Result.new(success: false, exit_code: 1, output: "Deploy lock found")
        end
      end
      LocalShell::Result.new(success: true, exit_code: 0, output: "out")
    end
  end

  test "self-deploy auto-releases a stale kamal lock and retries" do
    @app.update!(self_managed: true)
    @app.env_variables.create!(key: "KAMAL_REGISTRY_PASSWORD", value: "rpw")
    shell = LockedThenOkShell.new

    with_env("RAILS_MASTER_KEY" => "k") do
      KamalDeployer.new(@app, @deployment, shell: shell, allow_self_deploy: true).deploy!
    end

    assert_equal "succeeded", @deployment.reload.status, "should recover after releasing the lock"
    # `end_with?` no longer works: a self-describing app's kamal commands carry
    # `-d production`, so the destination is the last token, not the verb.
    assert shell.commands.any? { |c| c.include?("lock release") }, "expected a kamal lock release"
    assert_equal 2, shell.commands.count { |c| c.match?(/kamal deploy( -d \S+)?\z/) }, "expected deploy retried once"
    assert_match(/Stale kamal deploy lock/i, @deployment.log.to_s)
  end

  test "a non-self-managed deploy ALSO auto-releases a stale lock (DB invariant makes it safe)" do
    # The unique partial index guarantees one in-flight deploy per app, so a
    # "Deploy lock found" is always stale — safe to release-and-retry for any app.
    shell = LockedThenOkShell.new # @app is not self_managed
    deploy_with(shell)

    assert_equal "succeeded", @deployment.reload.status, "should recover after releasing the stale lock"
    assert shell.commands.any? { |c| c.include?("lock release") }, "expected a kamal lock release"
    assert_equal 2, shell.commands.count { |c| c.match?(/kamal deploy( -d \S+)?\z/) }, "expected deploy retried once"
  end

  test "a self-describing app writes the overlay + secrets and deploys with -d production" do
    @app.update!(self_describing: true)
    shell = FakeShell.new
    with_env("RAILS_MASTER_KEY" => "k") { deploy_with(shell) }

    checkout = File.join(@workspace, @app.slug)
    assert File.exist?(File.join(checkout, "config", "deploy.production.yml")), "overlay written into checkout"
    assert File.exist?(File.join(checkout, ".kamal", "secrets.production")), "secrets.production written"

    deploy_cmds = shell.runs.map { |r| r[:command].last.to_s }.select { |c| c.include?("kamal") && c.include?("deploy") }
    assert deploy_cmds.any? { |c| c.include?("-d production") }, "kamal deploy must use the production destination"
  end

  # GRANDFATHERED, not "default". Every new kamal app is self-describing now
  # (ADR 0003 made it compulsory); the only non-compliant apps are ones that predate
  # the rule, and they must keep deploying exactly as they did until someone migrates
  # them deliberately. That is the whole promise of the grandfather clause.
  test "a grandfathered app deploys unchanged: no overlay, no destination" do
    @app.update_columns(self_describing: false)
    shell = FakeShell.new
    with_env("RAILS_MASTER_KEY" => "k") { deploy_with(shell) }

    checkout = File.join(@workspace, @app.slug)
    refute File.exist?(File.join(checkout, "config", "deploy.production.yml")), "no overlay for default apps"

    deploy_cmds = shell.runs.map { |r| r[:command].last.to_s }.select { |c| c.include?("kamal") && c.include?(" deploy") }
    assert deploy_cmds.any?, "should still deploy"
    refute deploy_cmds.any? { |c| c.include?("-d ") }, "no destination flag for default apps"
  end

  test "a successful deploy runs gated migrations (db:migrate + abort_if_pending)" do
    shell = FakeShell.new
    with_env("RAILS_MASTER_KEY" => "k") { deploy_with(shell) }

    assert_equal "succeeded", @deployment.reload.status
    cmds = shell.runs.map { |r| r[:command].last.to_s }
    assert cmds.any? { |c| c.include?("app exec --reuse") && c.include?("db:migrate") }, "runs gated db:migrate in the container"
    assert cmds.any? { |c| c.include?("db:abort_if_pending_migrations") }, "verifies no pending migrations remain"
  end

  # A Kamal app need not be Rails: a Node, Go or static image has no bin/rails, so
  # running db:migrate in it fails every deploy. The `migrates` setting the Docker
  # path already honours is the declared opt-out; Kamal must honour it too.
  test "an app that does not migrate deploys without running bin/rails" do
    @app.update!(migrates: false)
    shell = FakeShell.new
    with_env("RAILS_MASTER_KEY" => "k") { deploy_with(shell) }

    assert_equal "succeeded", @deployment.reload.status, @deployment.log.to_s.last(2000)
    cmds = shell.runs.map { |r| r[:command].last.to_s }
    refute cmds.any? { |c| c.include?("bin/rails") }, "no Rails command may run for a non-migrating app"
    assert_match(/MIGRATION GATE OFF/, @deployment.log.to_s, "the opt-out is announced every deploy")
  end

  test "a failed migration fails the deploy — never marked succeeded (the recurring-500 guard)" do
    shell = FailOnShell.new("db:migrate")
    with_env("RAILS_MASTER_KEY" => "k") do
      KamalDeployer.new(@app, @deployment, shell: shell, allow_self_deploy: true).deploy!
    end

    assert_equal "failed", @deployment.reload.status, "a failed migration must fail the deploy"
    assert_match(/db:migrate failed/i, @deployment.log.to_s)
  end

  # The policy itself: routine callers (webhook/job/MCP/UI) must not be able to
  # make Conductor deploy itself — kamal kills the container mid-run, stranding
  # the deploy lock and blocking every later deploy.
  test "a self-managed deploy is REFUSED by default" do
    @app.update!(self_managed: true)

    KamalDeployer.new(@app, @deployment, shell: FakeShell.new(success: true)).deploy!

    assert_equal "failed", @deployment.reload.status
    assert_match(/deploy from CI/i, @deployment.log.to_s)
  end

  test "a stale lock is NOT reclaimed for a self-managed app — CI may hold it" do
    @app.update!(self_managed: true)
    shell = FakeShell.new(success: true)

    KamalDeployer.new(@app, @deployment, shell: shell).deploy!

    assert_not shell.runs.any? { |r| r[:command].join(" ").include?("lock release") },
               "must not grab a lock CI could be holding"
  end

  test "a self-managed deploy logs the replace-and-reconcile note" do
    @app.update!(self_managed: true)
    deploy_with(FakeShell.new(success: true))

    assert_match(/Self-managed deploy/i, @deployment.reload.log.to_s)
    assert_match(/reconciled when the new release boots/i, @deployment.log.to_s)
  end

  test "passes Conductor's env (incl. deploy host) to the kamal subprocess" do
    shell = FakeShell.new(success: true)
    deploy_with(shell)

    env = shell.runs.find { |r| r[:command].last.include?("kamal deploy") }[:env]
    assert_equal "skb_xyz", env["SECRET_KEY_BASE"]
    assert_equal "10.0.0.9", env["DEPLOY_SERVER_IP"]
    assert_equal "deploy", env["DEPLOY_SSH_USER"]
    assert env["SSH_KEYS"].present?, "expected the materialized ssh key path"
  end

  test "derives a Caddy-aware deploy config port from App#port" do
    configure_caddy_fixed_port(9080)
    @app.env_variables.create!(key: "CADDY_PUBLISH_PORT", value: "9999")
    shell = FakeShell.new(success: true)

    deploy_with(shell, skip_caddy_cutover: true)

    env = shell.runs.find { |run| run[:command].last.include?("kamal deploy") }[:env]
    assert_equal "9080", env["CADDY_PUBLISH_PORT"],
      "repo-specific ERB may consume this adapter variable, but App#port remains its only source"
  end

  test "does not leak the Caddy adapter variable onto a kamal-proxy box" do
    @server.update!(edge_type: "kamal_proxy")
    @app.env_variables.create!(key: "CADDY_PUBLISH_PORT", value: "9080")
    shell = FakeShell.new(success: true)

    deploy_with(shell)

    env = shell.runs.find { |run| run[:command].last.include?("kamal deploy") }[:env]
    refute env.key?("CADDY_PUBLISH_PORT"),
      "a stale Caddy selector must not disable kamal-proxy after an app moves boxes"
  end

  # THE TARGET VENUE, stated explicitly. This was the implicit default until the
  # build venue became a choice — DOCKER_HOST fired whenever the server had a key,
  # so where an app built was an accident of configuration. The mechanism it
  # documents is unchanged and still matters whenever `target` is chosen.
  test "the target venue builds over SSH (DOCKER_HOST), no docker.sock, and pins HOME for the Net::SSH roll" do
    @app.update!(build_venue: "target")
    shell = FakeShell.new(success: true)
    KamalDeployer.new(@app, @deployment, shell: shell).deploy!

    env = shell.runs.find { |r| r[:command].last.include?("kamal deploy") }[:env]
    assert_equal "ssh://deploy@10.0.0.9", env["DOCKER_HOST"]
    # The docker connhelper's ssh BINARY ignores $HOME (reads passwd ~/.ssh), so the
    # BUILD doesn't need it. But kamal's container ROLL uses Net::SSH, which resolves
    # ~/.ssh/config from $HOME — so HOME must point at the dir setup_ssh_home wrote
    # the IdentityFile stanza into, or the roll falls back to password auth (ENOTTY).
    assert_equal @ssh_root, env["HOME"], "HOME must point at the ssh-config dir for Net::SSH"
  end

  # calm.page's deploy 154 failed building on InventList's host as root: kamal's
  # builder name is a constant, so the record created by one app's deploy — with
  # that app's target baked into its endpoint — was reused by the next app's
  # deploy from the same container. Per-target buildx state makes that impossible.
  test "buildx state is isolated per target host, so one app cannot inherit another's builder" do
    shell = FakeShell.new(success: true)
    KamalDeployer.new(@app, @deployment, shell: shell).deploy!
    mine = shell.runs.find { |r| r[:command].last.include?("kamal deploy") }[:env]["BUILDX_CONFIG"]
    assert mine.present?, "expected buildx state to be pinned per deploy"
    assert_includes mine, "server-#{@server.id}"

    other_server = @org.servers.create!(name: "box-b", status: "online", ip_address: "10.0.0.99",
                                        ssh_key: @key, ssh_user: "deploy")
    other_app = @org.apps.create!(name: "Apptwo", slug: "apptwo", server: other_server,
                                  deploy_method: "kamal", repository_url: "https://github.com/x/z.git")
    other_shell = FakeShell.new(success: true)
    KamalDeployer.new(other_app, other_app.deployments.create!(user: @app.organization.users.first),
                      shell: other_shell).deploy!
    theirs = other_shell.runs.find { |r| r[:command].last.include?("kamal deploy") }[:env]["BUILDX_CONFIG"]

    refute_equal mine, theirs, "two targets sharing buildx state is how the builder leaks between apps"
  end

  test "writes an ssh config Host stanza + identity into the real ~/.ssh (what ssh reads)" do
    shell = SshStateShell.new(ssh_root: @ssh_root)
    KamalDeployer.new(@app, @deployment, shell: shell).deploy!

    # Asserted as of the moment kamal runs: the stanza is deliberately transient
    # now, removed with its key so nothing dangles afterwards.
    config = shell.stanza_at_kamal_time
    assert_includes config, "Host #{@server.ip_address}"
    assert_includes config, "StrictHostKeyChecking accept-new"
    assert_includes config, "UserKnownHostsFile #{File.join(@ssh_root, ".ssh", "known_hosts")}"
    assert_includes config, "conductor_appone_#{@deployment.id}", "expected this run's IdentityFile"
  end

  # Reproduces the production failure on InventList deploys 149/152: the stanza
  # named an IdentityFile that had already been deleted, and because it also says
  # `IdentitiesOnly yes`, ssh offered NO key, fell back to password auth, and died
  # with Errno::ENOTTY in the non-interactive job. Build and push had already
  # succeeded, so it read like "kamal was never given a key".
  test "cleanup removes the config stanza with the key, never leaving a dangling IdentityFile" do
    KamalDeployer.new(@app, @deployment, shell: FakeShell.new(success: true)).deploy!

    config_path = File.join(@ssh_root, ".ssh", "config")
    config = File.exist?(config_path) ? File.read(config_path) : ""
    identity = config[/IdentityFile (\S+)/, 1]

    if identity
      assert File.exist?(identity),
             "the stanza names #{identity}, which no longer exists — ssh would offer no key at all"
    else
      refute_includes config, "IdentitiesOnly", "no identity should mean no stanza"
    end
  end

  # The stanza is only useful while the key it names exists, so assert the pair
  # holds AT THE MOMENT kamal runs — not before, not after.
  class SshStateShell < FakeShell
    attr_reader :identity_at_kamal_time, :stanza_at_kamal_time
    def initialize(ssh_root:)
      super(success: true)
      @ssh_root = ssh_root
    end

    def run(*command, chdir: nil, env: {})
      if command.last.to_s.include?("kamal deploy")
        config_path = File.join(@ssh_root, ".ssh", "config")
        config = File.exist?(config_path) ? File.read(config_path) : ""
        @stanza_at_kamal_time = config
        identity = config[/IdentityFile (\S+)/, 1]
        @identity_at_kamal_time = identity && File.exist?(identity)
      end
      super
    end
  end

  test "the identity exists while kamal runs, and is gone afterwards" do
    shell = SshStateShell.new(ssh_root: @ssh_root)
    KamalDeployer.new(@app, @deployment, shell: shell).deploy!

    assert_includes shell.stanza_at_kamal_time, "Host #{@server.ip_address}",
                    "kamal needs the Host stanza while it runs"
    assert shell.identity_at_kamal_time,
           "the IdentityFile named by the stanza must exist while kamal runs — with " \
           "IdentitiesOnly yes, a missing file means ssh offers no key at all"

    config_after = File.read(File.join(@ssh_root, ".ssh", "config"))
    refute_includes config_after, "Host #{@server.ip_address}",
                    "the stanza must not outlive the key it points at"
  end

  test "repeat deploys never accumulate stanzas (one while running, none after)" do
    KamalDeployer.new(@app, @deployment, shell: FakeShell.new(success: true)).deploy!
    second = @app.deployments.create!(user: @app.organization.users.first)
    shell = SshStateShell.new(ssh_root: @ssh_root)
    KamalDeployer.new(@app, second, shell: shell).deploy!

    assert_equal 1, shell.stanza_at_kamal_time.scan("Host #{@server.ip_address}").size,
                 "the second run should upsert, not append a duplicate block"
    config = File.read(File.join(@ssh_root, ".ssh", "config"))
    assert_equal 0, config.scan("Host #{@server.ip_address}").size, "and clean up after itself"
  end

  test "pre-seeds the target host key into the real ~/.ssh/known_hosts (skip if already trusted)" do
    shell = FakeShell.new(success: true)
    KamalDeployer.new(@app, @deployment, shell: shell).deploy!

    seed = shell.runs.find { |r| r[:command].last.to_s.include?("ssh-keyscan") }
    assert seed, "expected an ssh-keyscan step to pre-trust the target host"
    assert_includes seed[:command].last, @server.ip_address
    assert_includes seed[:command].last, File.join(@ssh_root, ".ssh", "known_hosts")
    assert_includes seed[:command].last, "ssh-keygen -F", "should skip re-seeding if already trusted"
  end

  test "materializes and then cleans up the target ssh key" do
    captured = nil
    shell = FakeShell.new(success: true)
    # capture the key path the deployer used
    deployer = KamalDeployer.new(@app, @deployment, shell: shell)
    deployer.deploy!
    key_path = shell.runs.last[:env]["SSH_KEYS"]
    refute File.exist?(key_path), "ssh key file should be cleaned up after deploy"
  end

  test "clones via the deploy key (ssh url + GIT_SSH_COMMAND) for a private repo" do
    DeployKey.create!(app: @app, public_key: "ssh-ed25519 AAAA k", private_key: valid_private_key)
    shell = FakeShell.new(success: true)
    deploy_with(shell)

    sync = shell.runs.find { |r| r[:command].last.include?("git clone") }
    assert_includes sync[:command].last, "git@github.com:pavelabs/appone.git"
    assert_includes sync[:env]["GIT_SSH_COMMAND"].to_s, "ssh -i "
    assert_includes sync[:env]["GIT_SSH_COMMAND"].to_s, "IdentitiesOnly=yes"
  end

  test "clones via a GitHub App installation token (https + GIT_ASKPASS) when configured" do
    @org.update!(github_app_granted_at: Time.current)
    fake_app = Object.new
    def fake_app.clone_token_for(repo) = "ghs_installtoken"
    shell = FakeShell.new(success: true)

    GithubApp.stub(:from_config, fake_app) do
      KamalDeployer.new(@app, @deployment, shell: shell, allow_self_deploy: true).deploy!
    end

    sync = shell.runs.find { |r| r[:command].last.include?("git clone") }
    assert_includes sync[:command].last, "https://x-access-token@github.com/pavelabs/appone.git"
    assert sync[:env]["GIT_ASKPASS"].present?
    refute_includes sync[:command].last, "ghs_installtoken" # token never in the command
  end

  # The GitHub App is instance-wide and installed on the OPERATOR's GitHub orgs. With
  # open sign-up, a tenant org that points an app at one of those repos must not get
  # a clone token minted from the platform's installation — that is the operator's
  # source code.
  test "never mints a platform GitHub App clone token for an ungranted org" do
    # @org was created by a non-admin, so it holds no grant.
    asked = []
    fake_app = Object.new
    fake_app.define_singleton_method(:clone_token_for) { |repo| asked << repo; "ghs_platformtoken" }
    shell = FakeShell.new(success: true)

    GithubApp.stub(:from_config, fake_app) do
      KamalDeployer.new(@app, @deployment, shell: shell, allow_self_deploy: true).deploy!
    end

    assert_empty asked, "the platform App must not be asked for a tenant org's token"
    sync = shell.runs.find { |r| r[:command].last.include?("git clone") }
    refute_includes sync[:command].last, "x-access-token"
    assert_nil sync[:env]["GIT_ASKPASS"]
  end

  test "with open sign-up, an admin-granted org still clones via the GitHub App" do
    ENV["SIGNUP_MODE"] = "open"
    @org.update!(github_app_granted_at: Time.current)
    fake_app = Object.new
    def fake_app.clone_token_for(repo) = "ghs_installtoken"
    shell = FakeShell.new(success: true)

    GithubApp.stub(:from_config, fake_app) do
      KamalDeployer.new(@app, @deployment, shell: shell, allow_self_deploy: true).deploy!
    end

    sync = shell.runs.find { |r| r[:command].last.include?("git clone") }
    assert_includes sync[:command].last, "https://x-access-token@github.com/"
  ensure
    ENV.delete("SIGNUP_MODE")
  end

  test "uses the https url and no GIT_SSH_COMMAND when there is no deploy key" do
    shell = FakeShell.new(success: true)
    deploy_with(shell)

    sync = shell.runs.find { |r| r[:command].last.include?("git clone") }
    assert_includes sync[:command].last, "https://github.com/pavelabs/appone.git"
    assert_nil sync[:env]["GIT_SSH_COMMAND"]
  end

  test "marks the deployment failed when kamal deploy exits nonzero" do
    deploy_with(FakeShell.new(success: false))
    assert_equal "failed", @deployment.reload.status
  end

  test "fails fast when the app has no target host" do
    @server.update!(ip_address: nil)
    deployer = KamalDeployer.new(@app, @deployment, shell: FakeShell.new)
    deployer.deploy!
    assert_equal "failed", @deployment.reload.status
    assert_match "target host", deployer.error
  end

  # calm.page and platepose failed EVERY redeploy with "port is already
  # allocated" because the stop-first step keyed on a CADDY_PUBLISH_PORT env var
  # — a convention — instead of the condition. On a host-Caddy box kamal-proxy is
  # off, so the container publishes a fixed port and nothing can hold two
  # releases at once.
  test "a host-Caddy app stops the prior container first, even without CADDY_PUBLISH_PORT" do
    @app.server.update!(edge_type: "caddy")
    @app.update!(port: 9080)
    # A caddy-edge deploy is refused without an explicit role-level proxy:false,
    # so the config has to be realistic for the stop-first step to be reached.
    write_checkout_file("config/deploy.yml", "servers:\n  web:\n    proxy: false\n")
    shell = FakeShell.new(success: true)

    deploy_with(shell, skip_caddy_cutover: true)

    assert shell.runs.any? { |r| r[:command].join(" ").include?("app stop") },
           "a fixed-port app must free the port before booting the new release"
  end

  test "a kamal-proxy app does NOT stop first — the proxy holds both releases" do
    @app.server.update!(edge_type: "kamal_proxy")
    shell = FakeShell.new(success: true)

    deploy_with(shell)

    assert_not shell.runs.any? { |r| r[:command].join(" ").include?("app stop") },
               "stopping first on a proxied app would cause needless downtime"
  end

  # calm.page deploys 292/294/295: `kamal app stop` matches containers by their
  # CURRENT name, but when the name is already taken kamal RENAMES the incumbent
  # to <name>_replaced_<hash> before booting. The renamed container keeps running
  # and keeps 127.0.0.1:9080, so the stop found nothing and every boot died with
  # "port is already allocated". Free the port by what HOLDS it, not by its name.
  test "fixed-port app also stops a renamed incumbent still holding the published port" do
    configure_caddy_fixed_port
    # Same shape as the real incumbent, but wearing THIS app's service label.
    ssh = FakeSsh.new(output: "abc123|#{@app.resource_key}-web-latest_replaced_e0d5aad|#{@app.resource_key}")

    deploy_with(FakeShell.new(success: true), ssh: ssh, skip_caddy_cutover: true)

    assert ssh.commands.any? { |c| c.include?("--filter publish=9080") },
      "expected a lookup of whatever holds the fixed port: #{ssh.commands.inspect}"
    assert ssh.commands.any? { |c| c.include?("docker stop") && c.include?("abc123") },
      "expected the renamed incumbent to be stopped: #{ssh.commands.inspect}"
  end

  # Refusing to kill a stranger's container is the whole safety property here: a
  # fixed host port is exclusive, so if something ELSE holds it that is a genuine
  # conflict for a human, not something to silently terminate mid-deploy.
  test "a foreign container holding the port is reported, never stopped" do
    configure_caddy_fixed_port
    ssh = FakeSsh.new(output: "dead99|someone-elses-web|otherapp")

    deploy_with(FakeShell.new(success: true), ssh: ssh, skip_caddy_cutover: true)

    refute ssh.commands.any? { |c| c.include?("docker stop") },
      "must not stop another app's container: #{ssh.commands.inspect}"
  end

  # A kamal-proxy app keeps its zero-downtime roll: nothing frees a host port and
  # nothing stops the incumbent. It may still be PRUNED of dead leftovers, which is
  # a different operation — this test used to forbid both by asserting no commands
  # at all, which was broader than the property it meant to protect.
  test "a kamal-proxy app never has a host port freed or its incumbent stopped" do
    @server.update!(edge_type: "kamal_proxy")
    ssh = FakeSsh.new(output: "")

    deploy_with(FakeShell.new(success: true), ssh: ssh)

    refute ssh.commands.any? { |c| c.include?("--filter publish=") },
      "a proxied app publishes no exclusive host port: #{ssh.commands.inspect}"
    refute ssh.commands.any? { |c| c.include?("docker stop") },
      "the incumbent must keep serving until the proxy swaps"
  end

  # Review of PR #31: the ownership fallback matched any name merely STARTING with
  # a candidate, so an app whose service is a prefix of another's (`calm` vs
  # `calmpage`) would have been judged the owner and had a stranger's container
  # stopped mid-deploy — defeating the one safety property this step exists for.
  test "a container whose name merely starts with this app's service is NOT owned" do
    configure_caddy_fixed_port
    longer = "#{@app.resource_key}extra-web-abc123"
    ssh = FakeSsh.new(output: "dead99|#{longer}|#{@app.resource_key}extra")

    deploy_with(FakeShell.new(success: true), ssh: ssh, skip_caddy_cutover: true)

    refute ssh.commands.any? { |c| c.include?("docker stop") },
      "#{longer} belongs to a different app and must be left running: #{ssh.commands.inspect}"
  end

  test "the app's own role container is still recognised across the - separator" do
    configure_caddy_fixed_port
    ssh = FakeSsh.new(output: "abc123|#{@app.resource_key}-web-abc123|")

    deploy_with(FakeShell.new(success: true), ssh: ssh, skip_caddy_cutover: true)

    assert ssh.commands.any? { |c| c.include?("docker stop") && c.include?("abc123") },
      "an unlabelled container named <service>-web-<version> is ours: #{ssh.commands.inspect}"
  end

  # calm.page accumulated ELEVEN dead containers because every failed boot left one
  # behind and nothing ever removed them. Detecting them was not a solution: the
  # deploy that creates the junk is the thing that should clear it, and it knows
  # exactly which containers are its own.
  test "a deploy prunes its own dead boot artifacts afterwards" do
    configure_caddy_fixed_port
    ssh = FakeSsh.new(output: "junk1|#{@app.resource_key}-web-old|created\n" \
                              "junk2|#{@app.resource_key}-web-x_replaced_abc|exited")

    deploy_with(FakeShell.new(success: true), ssh: ssh, skip_caddy_cutover: true)

    pruned = ssh.commands.select { |c| c.include?("docker rm") }
    assert pruned.any? { |c| c.include?("junk1") }, "a never-started container must be removed: #{ssh.commands.inspect}"
    assert pruned.any? { |c| c.include?("junk2") }, "a _replaced_ leftover must be removed"
  end

  test "pruning never touches a running container" do
    configure_caddy_fixed_port
    ssh = FakeSsh.new(output: "live1|#{@app.resource_key}-web-current|running")

    deploy_with(FakeShell.new(success: true), ssh: ssh, skip_caddy_cutover: true)

    refute ssh.commands.any? { |c| c.include?("docker rm") && c.include?("live1") },
      "the live container serves traffic: #{ssh.commands.inspect}"
  end

  test "pruning never touches another app's container" do
    configure_caddy_fixed_port
    ssh = FakeSsh.new(output: "other1|someone-elses-web-abc|exited")

    deploy_with(FakeShell.new(success: true), ssh: ssh, skip_caddy_cutover: true)

    refute ssh.commands.any? { |c| c.include?("docker rm") }, "not ours to remove"
  end

  test "a FAILED deploy does not prune — the leftovers are the evidence" do
    configure_caddy_fixed_port
    ssh = FakeSsh.new(output: "junk1|#{@app.resource_key}-web-old|created")

    deploy_with(FailOnShell.new("kamal deploy"), ssh: ssh, skip_caddy_cutover: true)

    refute ssh.commands.any? { |c| c.include?("docker rm") },
      "removing artifacts of a failed deploy destroys what an operator needs to diagnose it"
  end

  # A validator must not be stricter than the thing it validates for. Rails checks
  # the master key's LENGTH only (`check_key_length`), and uses it via
  # `[key].pack("H*")`, so a non-hex 32-character key encrypts and decrypts fine.
  # Requiring hex blocked a live app from deploying with the very key it was already
  # running on. The guard's real purpose — catching a 128-character SECRET_KEY_BASE
  # pasted into this slot — survives on length alone.
  test "a 32-character non-hex master key is accepted, as Rails accepts it" do
    deployer = KamalDeployer.new(@app, @deployment)
    deployer.stub(:deploy_server, @server) do
      @app.stub(:deploy_env_pairs, [ [ "RAILS_MASTER_KEY", "Zx9!Qw2@Lm4#Pt6$Rv8%Kd0^Nf3&Hg5*" ] ]) do
        assert_equal 32, "Zx9!Qw2@Lm4#Pt6$Rv8%Kd0^Nf3&Hg5*".length
        assert deployer.send(:verify_managed_master_key), "Rails accepts this key; so must we"
      end
    end
  end

  test "a SECRET_KEY_BASE in the master key slot is still refused, by length" do
    deployer = KamalDeployer.new(@app, @deployment)
    deployer.stub(:deploy_server, @server) do
      @app.stub(:deploy_env_pairs, [ [ "RAILS_MASTER_KEY", "a" * 128 ] ]) do
        refute deployer.send(:verify_managed_master_key)
      end
    end
    assert_match(/128/, @deployment.reload.failure_reason.to_s)
    refute_match(/aaaa/, @deployment.failure_reason.to_s, "the failure must never echo the value")
  end
end
