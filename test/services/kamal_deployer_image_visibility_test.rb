require "test_helper"
require "tmpdir"

# The image-visibility gate where it actually has to hold: inside the deploy,
# between "Kamal has been told where to push" and "Kamal pushes".
class KamalDeployerImageVisibilityTest < ActiveSupport::TestCase
  include ActionMailer::TestHelper

  class FakeShell
    attr_reader :runs

    def initialize = @runs = []

    def run(*command, chdir: nil, env: {})
      @runs << command.last.to_s
      yield "…output…" if block_given?
      LocalShell::Result.new(success: true, exit_code: 0, output: "out")
    end

    def ran?(fragment) = @runs.any? { |c| c.include?(fragment) }
    def index_of(fragment) = @runs.index { |c| c.include?(fragment) }
  end

  class FakeSsh
    def execute_with_status(_command) = { success: true, exit_code: 0, output: "", stderr: "" }
  end

  # Stands in for RegistryVisibility, answering in order with its real Result.
  class Prober
    def initialize(statuses, coordinates)
      @statuses = statuses
      @coordinates = coordinates
      @asked = 0
    end

    def check
      status = @statuses[[ @asked, @statuses.size - 1 ].min]
      @asked += 1
      RegistryVisibility::Result.new(status: status, registry: @coordinates[:registry] || "docker.io",
                                     repository: @coordinates[:repository] || "derived/appone",
                                     detail: "the registry said #{status}")
    end
  end

  setup do
    @workspace = Dir.mktmpdir("deploy-vis-test")
    ENV["KAMAL_WORKSPACE"] = @workspace
    @ssh_root = Dir.mktmpdir("deploy-vis-sshhome")
    ENV["CONDUCTOR_SSH_HOME"] = @ssh_root
    @user = User.create!(email: "kdv@example.com")
    @org = Organization.create_for(@user, name: "Acme")
    @key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "10.0.0.9", ssh_key: @key, ssh_user: "deploy")
    @app = @org.apps.create!(name: "Appone", slug: "appone", server: @server, deploy_method: "kamal",
                             repository_url: "https://github.com/acme/appone.git", branch: "main", domain: "appone.example.com")
    @app.env_variables.create!(key: "SECRET_KEY_BASE", value: "skb_xyz")
    @app.env_variables.create!(key: "KAMAL_REGISTRY_USERNAME", value: "amember")
    @deployment = @app.deployments.create!(user: @user)
    @shell = FakeShell.new
    @probed = []
  end

  teardown do
    ENV.delete("KAMAL_WORKSPACE")
    ENV.delete("CONDUCTOR_SSH_HOME")
    FileUtils.remove_entry(@workspace) if @workspace && Dir.exist?(@workspace)
    FileUtils.remove_entry(@ssh_root) if @ssh_root && Dir.exist?(@ssh_root)
  end

  # Deploys with the registry answering `statuses` in order, and returns whether
  # the deploy went through. @probed records the coordinates the deployer asked about.
  def deploy(*statuses, app: @app, deployment: @deployment, **deployer_options)
    factory = lambda do |_app, **coordinates|
      @probed << coordinates
      Prober.new(statuses, coordinates)
    end
    deployer = KamalDeployer.new(app, deployment, shell: @shell, ssh: FakeSsh.new, **deployer_options)
    RegistryVisibility.stub(:new, factory) do
      deployer.stub(:caddy_cutover, nil) { deployer.deploy! }
    end
  end

  def fixed_port_on_a_caddy_edge
    @server.update!(edge_type: "caddy")
    @app.update!(port: 9080)
    path = File.join(@workspace, @app.slug, "config/deploy.yml")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "servers:\n  web:\n    proxy: false\n")
  end

  def log = @deployment.reload.log.to_s

  # ── before the push ───────────────────────────────────────────────────────

  test "a public repository stops the deploy before kamal builds, pushes or boots anything" do
    assert_not deploy(:public)

    assert_not @shell.ran?("kamal"), "no kamal command may run once the image is known to be public"
    assert_match(/ERROR: amember\/appone on docker.io is PUBLIC/, log)
  end

  # Nothing was built, pushed, stopped or booted. The app is still serving its
  # last release, so the DEPLOY was refused — the app did not fail at anything.
  test "a refusal is recorded as blocked, with its reason, and leaves the app's own status alone" do
    @app.update_columns(status: "running")

    deploy(:public)

    @deployment.reload
    assert_equal "blocked", @deployment.status
    assert @deployment.completed_at
    assert_equal "running", @app.reload.status
    assert_match(/is PUBLIC/, @deployment.failure_reason)
    assert_equal "image_visibility", @deployment.preflight_blockers.first["key"]
  end

  test "a refused deploy does not hold the app's deploy slot" do
    deploy(:public)

    assert_nothing_raised { @app.deployments.create!(user: @user) }
  end

  test "a refused deploy alerts, because the operator was told it had started" do
    assert_enqueued_emails(1) { deploy(:public) }
  end

  test "a private repository deploys, and the log says what was verified" do
    assert deploy(:private)

    assert_equal "succeeded", @deployment.reload.status
    assert_match(/image visibility: the registry said private/, log)
  end

  # The repository asked about is read back out of the overlay this deploy wrote —
  # what Kamal was TOLD — rather than derived a second time.
  test "the registry is asked about the destination written into the overlay" do
    @app.env_variables.create!(key: "KAMAL_IMAGE_NAMESPACE", value: "anorg")
    @app.env_variables.create!(key: "KAMAL_REGISTRY_SERVER", value: "ghcr.io")

    deploy(:private)

    overlay = YAML.safe_load(File.read(File.join(@workspace, "appone", "config/deploy.production.yml")))
    assert_equal [ { registry: "ghcr.io", repository: "anorg/appone" } ], @probed
    assert_equal overlay["image"], @probed.first[:repository]
    assert_equal overlay.dig("registry", "server"), @probed.first[:registry]
  end

  test "the gate runs after the overlay is written and before the first kamal command" do
    order = []
    @shell.define_singleton_method(:run) do |*command, **options, &block|
      order << :kamal if command.last.to_s.include?("kamal") && !order.include?(:kamal)
      super(*command, **options, &block)
    end
    factory = lambda do |_app, **coordinates|
      order << (File.exist?(File.join(@workspace, "appone", "config/deploy.production.yml")) ? :probe_after_overlay : :probe_too_early)
      Prober.new([ :private ], coordinates)
    end

    deployer = KamalDeployer.new(@app, @deployment, shell: @shell, ssh: FakeSsh.new)
    RegistryVisibility.stub(:new, factory) { deployer.deploy! }

    assert_equal %i[probe_after_overlay kamal], order
  end

  test "a deliberately public image deploys, with the warning in the log" do
    @app.env_variables.create!(key: "IMAGE_MAY_BE_PUBLIC", value: "true")

    assert deploy(:public)

    assert_match(/WARNING: amember\/appone on docker.io is PUBLIC, and IMAGE_MAY_BE_PUBLIC declares/, log)
  end

  test "a registry that cannot be asked warns and the deploy goes on" do
    assert deploy(:unknown)

    assert_equal "succeeded", @deployment.reload.status
    assert_match(/WARNING: image visibility could not be verified/, log)
  end

  # No fake at all: the suite refuses a real registry connection, the prober
  # calls that unknown, and a deploy is not stopped by a registry being down.
  test "an unreachable registry never stops a deploy" do
    deployer = KamalDeployer.new(@app, @deployment, shell: @shell, ssh: FakeSsh.new)

    assert deployer.deploy!
    assert_equal "unknown", @app.reload.image_visibility["status"]
  end

  test "a grandfathered app deploys with visibility reported as unverified" do
    @app.update_column(:self_describing, false)
    deployer = KamalDeployer.new(@app, @deployment, shell: @shell, ssh: FakeSsh.new)

    assert deployer.deploy!
    assert_match(/WARNING: image visibility could not be verified: this app's image coordinates come from/, log)
  end

  # A transfer never goes through the preflight — it calls the deployer directly.
  # The gate is in the deployer so that it cannot be walked around.
  test "a transfer to another server is gated like any other deploy" do
    other = @org.servers.create!(name: "box-b", status: "online", ip_address: "10.0.0.10", ssh_key: @key, ssh_user: "deploy")
    @deployment.update_columns(status: "succeeded")
    transfer = @app.deployments.create!(server: other, status: "pending", kind: "transfer")

    assert_not deploy(:public, deployment: transfer, target_server: other)

    assert_equal "blocked", transfer.reload.status
    assert_not @shell.ran?("kamal")
  end

  # A fault in the gate is not evidence of anything, and a deploy a healthy gate
  # would have passed must not be stopped by a broken one.
  test "a gate that breaks does not stop the deploy, and says it verified nothing" do
    deployer = KamalDeployer.new(@app, @deployment, shell: @shell, ssh: FakeSsh.new)

    RegistryVisibility.stub(:new, ->(*, **) { raise "boom" }) { assert deployer.deploy! }

    assert_equal "succeeded", @deployment.reload.status
    assert_match(/WARNING: image visibility was not verified — the check itself failed \(RuntimeError\)/, log)
  end

  # The guard around the gate ends where the decision begins. Once the gate has
  # said "refuse", a failure to RECORD the refusal must not turn it into "go on".
  test "a refusal that cannot be recorded still stops the deploy" do
    deployer = KamalDeployer.new(@app, @deployment, shell: @shell, ssh: FakeSsh.new)
    factory = ->(_app, **coordinates) { Prober.new([ :public ], coordinates) }

    RegistryVisibility.stub(:new, factory) do
      @deployment.stub(:refuse!, ->(*, **) { raise ActiveRecord::StatementInvalid, "no" }) do
        assert_not deployer.deploy!
      end
    end

    assert_not @shell.ran?("kamal"), "a public verdict must never be followed by a build or a push"
    assert_not_includes %w[pending building deploying], @deployment.reload.status
  end

  # Reporting is not deciding. A page that cannot be told about a refusal must
  # not get the refusal rewritten as a failure of an app that is still serving.
  test "a refusal that cannot be broadcast is still a refusal, not a failure of the app" do
    @app.update_columns(status: "running")
    deployer = KamalDeployer.new(@app, @deployment, shell: @shell, ssh: FakeSsh.new)
    factory = ->(_app, **coordinates) { Prober.new([ :public ], coordinates) }

    RegistryVisibility.stub(:new, factory) do
      deployer.stub(:broadcast_status, ->(_status) { raise "cable down" }) { assert_not deployer.deploy! }
    end

    assert_equal "blocked", @deployment.reload.status
    assert_equal "running", @app.reload.status
  end

  # Whatever is already in the snapshot, it must not be able to stand between a
  # public verdict and the refusal being written down.
  test "a snapshot that is not a list of blockers cannot stop a refusal being recorded" do
    @app.update_columns(status: "running")
    [ "{}", "null", "not json", "7" ].each do |snapshot|
      @deployment.update_columns(status: "pending", preflight_snapshot: snapshot)

      deploy(:public)

      assert_equal "blocked", @deployment.reload.status, "snapshot #{snapshot.inspect}"
      assert_equal "running", @app.reload.status
      assert_equal [ "image_visibility" ], @deployment.preflight_blockers.map { |b| b["key"] }
    end
  end

  # refuse! commits and THEN its commit callbacks broadcast to the page. One of
  # those raising is a reporting failure of a refusal that is already recorded.
  test "a refusal whose own commit callbacks raise is still a recorded refusal" do
    @app.update_columns(status: "running")
    deployer = KamalDeployer.new(@app, @deployment, shell: @shell, ssh: FakeSsh.new)
    factory = ->(_app, **coordinates) { Prober.new([ :public ], coordinates) }
    committed_then_raised = lambda do |message, **options|
      @deployment.__minitest_stub__refuse!(message, **options)
      raise "turbo broadcast failed"
    end

    RegistryVisibility.stub(:new, factory) do
      @deployment.stub(:refuse!, committed_then_raised) { assert_not deployer.deploy! }
    end

    assert_equal "blocked", @deployment.reload.status
    assert_equal "running", @app.reload.status
    assert_not @shell.ran?("kamal")
  end

  test "a forced deploy keeps the blockers it overrode when it is refused" do
    @deployment.update_columns(forced: true, preflight_snapshot: [ { key: "audit", label: "Server audit", detail: "at risk" } ].to_json)

    deploy(:public)

    assert_equal %w[audit image_visibility], @deployment.reload.preflight_blockers.map { |b| b["key"] }
  end

  # Conductor sends a CI build a commit and nothing else. What it verified is
  # where the deploy pulls from, and the log must not pass that off as more.
  test "an app built by its own CI workflow is told what was and was not checked" do
    @app.update_columns(ci_build_workflow: "build.yml")

    deploy(:private)

    assert_match(/NOTE: this app's image is built and pushed by its own CI workflow \(build.yml\)/, log)
    assert_match(/cannot see where that workflow pushes/, log)
  end

  # ── after the push ────────────────────────────────────────────────────────

  # An observation must never stand between a booted release and the steps that
  # finish it: asked last, after the migrations the new release needs.
  test "the question after the push waits until the release is finished" do
    asked_after = []
    shell = @shell
    factory = lambda do |_app, **coordinates|
      prober = Prober.new(%i[unpublished private], coordinates)
      prober.define_singleton_method(:check) { asked_after << shell.runs.dup; super() }
      prober
    end
    deployer = KamalDeployer.new(@app, @deployment, shell: @shell, ssh: FakeSsh.new)

    RegistryVisibility.stub(:new, factory) { assert deployer.deploy! }

    assert_equal 2, asked_after.size
    assert(asked_after.last.any? { |c| c.include?("kamal deploy") }, "the second question follows the push")
    assert_equal @shell.runs, asked_after.last, "nothing the release needs may run after the second question"
  end

  test "a finished release is not undone by a report that cannot be written" do
    deployer = KamalDeployer.new(@app, @deployment, shell: @shell, ssh: FakeSsh.new)
    gate = Struct.new(:before) do
      def before_push = before
      def after_push(_before) = raise("the report broke")
    end.new(ImageVisibilityGate::Decision.new(
              allowed: true, level: :warn, message: "unpublished",
              result: RegistryVisibility::Result.new(status: :unpublished, registry: "docker.io",
                                                     repository: "amember/appone", detail: "not yet")
            ))

    deployer.stub(:image_visibility_gate, gate) { assert deployer.deploy! }

    assert_equal "succeeded", @deployment.reload.status
    assert_match(/was not re-checked after the push — the check itself failed/, log)
  end

  # A failed deploy has already marked its row finished, so a retry may start at
  # once. Nothing slow may run in that worker after that point.
  test "a deploy that failed is not asked about again" do
    asked = 0
    factory = lambda do |_app, **coordinates|
      prober = Prober.new(%i[unpublished public], coordinates)
      prober.define_singleton_method(:check) { asked += 1; super() }
      prober
    end
    failing = FakeShell.new
    failing.define_singleton_method(:run) do |*command, **options, &block|
      result = super(*command, **options, &block)
      next result unless command.last.to_s.include?("kamal deploy")

      LocalShell::Result.new(success: false, exit_code: 1, output: "boot failed")
    end
    deployer = KamalDeployer.new(@app, @deployment, shell: failing, ssh: FakeSsh.new)

    RegistryVisibility.stub(:new, factory) { assert_not deployer.deploy! }

    assert_equal 1, asked
    assert_equal "failed", @deployment.reload.status
  end


  # Where the push and the boot are one kamal command there is no seam to stop
  # at: by the time the push can be seen, the release is live. Failing then would
  # un-publish nothing, so it is recorded, logged, and refused on the NEXT deploy.
  test "a repository this deploy created public is logged and recorded, and the release stands" do
    assert deploy(:unpublished, :public)

    assert_equal "succeeded", @deployment.reload.status
    assert_match(/WARNING: THIS DEPLOY PUBLISHED amember\/appone on docker.io/, log)
    assert_equal "public", @app.reload.image_visibility["status"]
  end

  test "a repository this deploy created private is confirmed once the push has landed" do
    assert deploy(:unpublished, :private)

    assert_match(/image visibility after the push: the registry said private/, log)
    assert_equal "private", @app.reload.image_visibility["status"]
  end

  # After the push the source is published or it is not, and stopping changes
  # neither — so a fixed-port app is treated like every other: the release
  # completes, the verdict is reported, and the next deploy is what refuses.
  test "a fixed-port app is reported on after the push like any other" do
    fixed_port_on_a_caddy_edge

    assert deploy(:unpublished, :public)

    assert_equal "succeeded", @deployment.reload.status
    assert_operator @shell.index_of("kamal build push"), :<, @shell.index_of("kamal app stop")
    assert_match(/WARNING: THIS DEPLOY PUBLISHED/, log)
    assert_equal "public", @app.reload.image_visibility["status"]
  end
end
