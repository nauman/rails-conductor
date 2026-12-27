require "test_helper"

# What an agent needs to set up an app somebody else wrote.
class ThirdPartyAppToolsTest < ActiveSupport::TestCase
  setup do
    @user = User.create!(email: "tp@example.com")
    @org = Organization.create_for(@user, name: "Acme")
    Current.organization = @org
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.1", ssh_key: key)
  end

  teardown { Current.reset }

  def app_tool(**input) = ConductorAppTool.new(user: @user).call(input.transform_keys(&:to_s))
  def config_tool(**input) = ConductorAppConfigTool.new(user: @user).call(input.transform_keys(&:to_s))
  def make_app(**attributes) = @org.apps.create!({ name: "Shop", server: @server, deploy_method: "docker", source_image: "shop:1", port: 9101 }.merge(attributes))

  def with_containers(ids, success: true)
    ssh = Object.new
    ssh.define_singleton_method(:execute_with_status) { |_| { success: success, stdout: ids, stderr: "", output: ids } }
    SshConnection.stub(:new, ssh) { yield }
  end

  test "create runs a published image, with storage and limits" do
    res = app_tool(action: "create", name: "Shop", deploy_method: "docker", server_name: "box", source_image: "ghcr.io/acme/shop:v1",
                   volumes: [ "uploads:/uploads" ], memory_limit: "1g", cpu_limit: 0.5, pids_limit: 200)
    assert res.success?, res.error
    app = App.find(res.value[:id])
    assert_equal [ "ghcr.io/acme/shop:v1", [ "uploads:/uploads" ], "1g", 0.5, 200, "other", false ],
                 [ app.source_image, app.volumes, app.memory_limit, app.cpu_limit.to_f, app.pids_limit, app.app_type, app.migrates ]

    assert_match(/repository_url to build from, or a source_image/, app_tool(action: "create", name: "None", deploy_method: "docker").error)
  end

  test "update changes them, and says the hold and the venue as they are" do
    app = make_app
    res = app_tool(action: "update", app_id: app.id, volumes: [], memory_limit: "2g", deploy_hold: true)
    assert res.success?, res.error
    assert_equal [ true, "target", "2g", [] ], res.value.values_at(:deploy_hold, :build_venue, :memory_limit, :volumes)
  end

  # The same choice as repository_url: whose code runs.
  test "an editor cannot point an app at another image, and cannot delete one" do
    assert_equal :repository, ToolAuthorization.capability_for("conductor_app", "update", { "source_image" => "evil:1" })
    assert_equal :destroy, ToolAuthorization.capability_for("conductor_app", "delete", {})
    refute ToolAuthorization.read_only?("conductor_app", "delete")
    refute ToolAuthorization.read_only?("conductor_app_config", "generate_env")
  end

  test "a generated secret is stored and never shown" do
    app = make_app
    res = config_tool(action: "generate_env", app_id: app.id, key: "JWT_SECRET")
    assert res.success?, res.error
    var = app.env_variables.find_by!(key: "JWT_SECRET")
    assert_match(/\A\h{64}\z/, var.value)
    assert var.secret
    refute_includes res.value.to_json, var.value

    before = var.value
    again = config_tool(action: "generate_env", app_id: app.id, key: "JWT_SECRET")
    refute again.success?
    refute_includes again.error, before
    assert_equal before, var.reload.value, "an encryption key replaced in passing loses what it encrypted"

    assert config_tool(action: "generate_env", app_id: app.id, key: "JWT_SECRET", replace: true, format: "base64", bytes: 32).success?
    assert_equal 32, Base64.strict_decode64(var.reload.value).bytesize
  end

  test "a generated secret keeps a migration-only key migration-only" do
    app = make_app
    app.migration_env_variables.create!(key: "MIGRATOR_PASSWORD", value: "old")
    refute config_tool(action: "generate_env", app_id: app.id, key: "MIGRATOR_PASSWORD").success?
    assert config_tool(action: "generate_env", app_id: app.id, key: "MIGRATOR_PASSWORD", replace: true).success?
    assert_empty app.env_variables.reload
  end

  test "what cannot be generated is refused" do
    app = make_app
    [ { bytes: 4 }, { bytes: 65 }, { bytes: "x" }, { bytes: nil }, { format: "rot13" }, { key: "lower" }, { key: "" } ].each do |bad|
      refute config_tool(action: "generate_env", app_id: app.id, key: "A_KEY", **bad).success?, bad.inspect
    end
    assert_equal 0, EnvVariable.count
  end

  test "delete says what would go, then deletes the record only" do
    app = make_app
    app.env_variables.create!(key: "A", value: "b")
    with_containers("") do
      res = app_tool(action: "delete", app_id: app.id)
      assert res.success?, res.error
      assert_equal [ false, 1 ], res.value.values_at(:deleted, :env_variables)
      assert App.exists?(app.id)

      assert app_tool(action: "delete", app_id: app.id, confirm: true).value[:deleted]
      refute App.exists?(app.id)
    end
  end

  test "delete refuses while something of the app's is on a server, or nobody can tell" do
    app = make_app
    with_containers("c1\nc1\nc2\n") { assert_match(/still has 2 containers on box/, app_tool(action: "delete", app_id: app.id, confirm: true).error) }
    with_containers("", success: false) { assert_match(/could not look for/, app_tool(action: "delete", app_id: app.id, confirm: true).error) }
    native = make_app(name: "Old", deploy_method: "native", source_image: nil, deployed_at: Time.current)
    assert_match(/cannot tell whether it still runs/, app_tool(action: "delete", app_id: native.id, confirm: true).error)
    app.deployments.create!(status: "deploying")
    with_containers("") { assert_match(/deploy in progress/, app_tool(action: "delete", app_id: app.id, confirm: true).error) }
    assert_equal 2, App.count
  end

  test "delete looks on the servers the app has left, and keeps an app with work or history" do
    app = make_app
    second = @org.servers.create!(name: "new", status: "online", ip_address: "10.0.0.2", ssh_key: @server.ssh_key)
    AppFormChange.new(app).apply!(server_id: second.id)
    ssh_for = lambda do |server, *|
      Object.new.tap { |ssh| ssh.define_singleton_method(:execute_with_status) { |_| { success: true, stdout: server.name == "box" ? "c1\n" : "" } } }
    end
    SshConnection.stub(:new, ssh_for) { assert_match(/1 container on box/, app_tool(action: "delete", app_id: app.id, confirm: true).error) }

    CronJob.new(organization: @org, app_id: app.id, server_id: second.id, name: "x", schedule: "hourly", cron_expression: "0 * * * *", command: "true").save!(validate: false)
    with_containers("") { assert_match(/scheduled jobs/, app_tool(action: "delete", app_id: app.id).error) }
    assert App.exists?(app.id)
  end

  test "two apps of one name: neither is picked" do
    app = make_app
    make_app(slug: "shop-again")
    refute config_tool(action: "generate_env", app_name: "Shop", key: "A").success?
    assert config_tool(action: "generate_env", app_id: app.id, key: "A").success?
    assert_empty Dir[Rails.root.join("app/tools/**/*.rb")].select { |f| File.read(f).include?("visible_apps.find_by(name:") }
  end

  test "an app becomes a docker app and gets its image in one update" do
    app = @org.apps.create!(name: "Move", server: @server, deploy_method: "native", repository_url: "https://github.com/x/y.git")
    res = app_tool(action: "update", app_id: app.id, deploy_method: "docker", source_image: "shop:1", memory_limit: "1g")
    assert res.success?, res.error
    assert_equal [ "docker", "shop:1", 2 ], [ app.reload.deploy_method, app.source_image, app.infra_revision ]

    refute app_tool(action: "update", app_id: app.id, deploy_method: "native").success?, "an image has no meaning there"
    other = @org.apps.create!(name: "Stay", server: @server, deploy_method: "native")
    refute app_tool(action: "update", app_id: other.id, deploy_method: "docker", source_image: "no-tag").success?
    assert_equal [ "native", 1 ], [ other.reload.deploy_method, other.infra_revision ], "all or nothing"
  end

  test "delete's look for containers finds the ones the app has had, by label and by name" do
    app = make_app
    seen = nil
    ssh = Object.new
    ssh.define_singleton_method(:execute_with_status) { |c| seen ||= c; { success: true, stdout: "" } }
    SshConnection.stub(:new, ssh) { app_tool(action: "delete", app_id: app.id) }
    in_a_sandbox do |dir|
      File.write("#{dir}/docker", %(#!/bin/sh\necho "$*" >> #{dir}/log\n))
      File.chmod(0o755, "#{dir}/docker")
      assert_equal 0, run_shell(seen, env: { "PATH" => dir }).last
      assert_equal [ "label=service=app-#{app.id}", "label=service=shop", "name=^/conductor-shop$", "name=^/app-#{app.id}-db$", "name=^/shop-db$" ].map { |f| "ps -aq -f #{f}" } + [ "ps -a --format {{.ID}}|{{.Names}}|{{.Image}}" ], File.readlines("#{dir}/log", chomp: true)
      File.write("#{dir}/docker", "#!/bin/sh\nexit 1\n")
      refute_equal 0, run_shell(seen, env: { "PATH" => dir }).last, "a docker that fails is not a server without containers"
    end
  end

  test "delete sees a release nobody labelled, and leaves other apps' containers out of it" do
    app = make_app
    make_app(name: "Shop Admin")
    others = "c1|shop-admin-web|conductor/shop-admin:1\nc2|proxy|caddy:2\n"
    with_containers(others) { assert app_tool(action: "delete", app_id: app.id).success? }
    app.update!(source_image: "metabase/metabase:v1")
    [ "c3|shop-web-abc123|conductor/shop:abc1234", "c3|shop-db|postgres:17", "c3|shop-web|metabase/metabase:v0" ].each do |mine|
      with_containers("#{others}#{mine}\n") { assert_match(/still has 1 container on box/, app_tool(action: "delete", app_id: app.id, confirm: true).error) }
    end
    assert App.exists?(app.id)
  end

  test "delete waits after a deploy was cancelled, for its worker may still be going" do
    app = make_app
    deployment = app.deployments.create!(status: "deploying")
    deployment.cancel!
    with_containers("") do
      assert_match(/cancelled less than 2 hours ago/, app_tool(action: "delete", app_id: app.id, confirm: true).error)
      travel(3.hours) { assert app_tool(action: "delete", app_id: app.id, confirm: true).value[:deleted] }
    end
  end

  test "delete refuses when a deploy ran while it looked at the server" do
    app = make_app
    ssh = Object.new
    ssh.define_singleton_method(:execute_with_status) do |_|
      app.deployments.create!(status: "succeeded")
      { success: true, stdout: "" }
    end
    SshConnection.stub(:new, ssh) { assert_match(/was deployed while/, app_tool(action: "delete", app_id: app.id, confirm: true).error) }
    assert App.exists?(app.id)
  end

  test "sync says a container that is up is up, whoever started it" do
    ssh = Object.new
    ssh.define_singleton_method(:execute) { |_| %({"Status":"running","StartedAt":"2026-12-27T00:00:00Z"}\n__RC__:0) }
    ssh.define_singleton_method(:success?) { true }
    { "stopped" => "running", "failed" => "running", "running" => "running", "deploying" => "deploying" }.each do |was, is|
      app = make_app(name: "App #{was}", status: was)
      SshConnection.stub(:new, ssh) { assert ContainerStatus.new(app).sync! }
      assert_equal [ is, "running" ], [ app.reload.status, app.container_status ], was
    end
  end

  test "sync says when the container is older than the deploy that failed" do
    app = make_app(status: "failed")
    app.deployments.create!(status: "failed", completed_at: Time.utc(2026, 12, 27, 1))
    ssh = Object.new
    ssh.define_singleton_method(:execute) { |_| %({"Status":"running","StartedAt":"2026-12-27T00:00:00Z"}\n__RC__:0) }
    ssh.define_singleton_method(:success?) { true }
    SshConnection.stub(:new, ssh) { ContainerStatus.new(app).sync! }
    assert_match(/Last deploy failed.*previous release/, app.reload.status_check_error)
  end

  test "preflight describes what a docker deploy does" do
    rows = DeployPreflight.new(make_app(source_image: nil, repository_url: "https://github.com/x/y.git", app_type: "rails", build_venue: "control")).check.checks.index_by(&:key)
    assert_equal :ok, rows[:migrations].status
    assert_match(/pre-swap/, rows[:migrations].detail)
    assert_match(/target/, rows[:venue].detail)
    assert_match(/next build: box/, rows[:build].detail)
    assert_match(/nothing is built: shop:1 is pulled/, DeployPreflight.new(make_app(name: "Img")).check.checks.find { |c| c.key == :venue }.detail)
  end

  test "a deploy of a published image is verified against the image" do
    app = make_app
    deployment = app.deployments.create!(status: "succeeded", deploy_method: "docker", release_version: "ab12ab12ab12")
    ssh = Object.new
    ssh.define_singleton_method(:execute_with_status) { |_| { success: true, stdout: "conductor-shop|conductor/shop:ab12ab12ab12\n", output: "conductor-shop|conductor/shop:ab12ab12ab12\n" } }
    ssh.define_singleton_method(:execute) { |_| "conductor-shop|conductor/shop:ab12ab12ab12\n" }
    ssh.define_singleton_method(:success?) { true }
    ssh.define_singleton_method(:error) { nil }
    detector = ReleaseDriftDetector.new(app, ssh: ssh)
    assert_equal "in_sync", detector.result.status, detector.result.detail
    assert_equal "pass", DeploymentVerifier.new(deployment, drift: detector).send(:running_sha_check)["status"]
  end
end
