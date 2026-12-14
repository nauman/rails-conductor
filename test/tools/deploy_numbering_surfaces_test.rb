require "test_helper"

# Every surface that names a deployment carries the app's own deploy number and
# says plainly that the id is fleet-wide — the number an operator counts by and
# the warning that keeps them from reading a skipped id as a missing deploy.
class DeployNumberingSurfacesTest < ActiveSupport::TestCase
  setup do
    @user = User.create!(email: "num@example.com", admin: true)
    @org = Organization.create_for(@user, name: "Acme")
    @key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "192.0.2.10",
                                   ssh_key: @key, ssh_user: "deploy")
    @app = @org.apps.create!(name: "Appone", slug: "appone", server: @server, deploy_method: "docker",
                             repository_url: "https://github.com/x/y.git")
    @other = @org.apps.create!(name: "Apptwo", slug: "apptwo", server: @server, deploy_method: "docker")
  end

  def assert_numbered(payload, deployment, number)
    assert_equal deployment.id, payload[:deployment_id] || payload[:id]
    assert_equal number, payload[:app_deploy_number]
    assert_equal "#{deployment.app.name} deploy ##{number}", payload[:deploy_label]
  end

  test "conductor_read deployment returns the per-app number and the fleet-wide note" do
    @app.deployments.create!(status: "succeeded")
    @other.deployments.create!(status: "succeeded")
    second = @app.deployments.create!(status: "succeeded")

    res = DeploymentLogTool.new(user: @user).call("deployment_id" => second.id)

    assert_numbered(res.value, second, 2)
    assert_match(/fleet-wide/, res.value[:deployment_id_scope])
  end

  test "situation numbers in-flight and recent deployments and explains the id" do
    done = @app.deployments.create!(status: "succeeded")
    running = @other.deployments.create!(status: "deploying")

    snap = FleetSituation.new(server_scope: @org.servers).snapshot

    assert_numbered(snap[:recent].find { |r| r[:id] == done.id }, done, 1)
    assert_numbered(snap[:in_flight].find { |r| r[:id] == running.id }, running, 1)
    assert_match(/fleet-wide/, snap[:deployment_id_scope])
  end

  test "a failed deploy's attention item carries its per-app number" do
    failed = @app.deployments.create!(status: "failed")

    item = FleetSituation.new(server_scope: @org.servers).snapshot[:needs_attention]
                         .find { |i| i[:kind] == "failed_deploy" }

    assert_equal 1, item[:app_deploy_number]
    assert_equal failed.id, item[:deployment_id]
  end

  test "a blocked deploy result is numbered too" do
    @app.update!(deploy_hold: true, deploy_hold_reason: "thread owed")

    res = DeployAppTool.new(user: @user).call("app_id" => @app.id)

    assert_equal "blocked", res.value[:status]
    assert_numbered(res.value, @app.deployments.last, 1)
  end

  test "a started deploy result is numbered" do
    @app.deployments.create!(status: "succeeded")

    res = DeployAppTool.new(user: @user).call("app_id" => @app.id)

    assert_equal "started", res.value[:status], res.value.inspect
    assert_numbered(res.value, @app.deployments.order(:id).last, 2)
    assert_match(/Appone deploy #2/, res.value[:message])
    assert_match(/fleet-wide/, res.value[:deployment_id_scope])
  end

  test "conductor_read deployment carries the migration record and the verification" do
    d = @app.deployments.create!(status: "succeeded",
                                 migration: { "status" => "succeeded", "exit_code" => 0, "command" => "bin/migrate" },
                                 verification: { "passed" => true, "checks" => [] })

    res = DeploymentLogTool.new(user: @user).call("deployment_id" => d.id)

    assert_equal 0, res.value[:migration]["exit_code"]
    assert_equal true, res.value[:verification]["passed"]
  end

  test "a succeeded deploy not yet verified says pending, not passed" do
    d = @app.deployments.create!(status: "succeeded")

    res = DeploymentLogTool.new(user: @user).call("deployment_id" => d.id)

    assert_equal "pending", res.value[:verification]["status"]
    assert_nil res.value[:verification]["passed"]
  end
end
