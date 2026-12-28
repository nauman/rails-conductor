require "test_helper"

class AppTypeTest < ActiveSupport::TestCase
  setup do
    @user = User.create!(email: "types@example.com")
    @org = Organization.create_for(@user, name: "Acme")
  end

  def create(**attributes) = @org.apps.create!(name: "web", repository_url: "https://github.com/x/y.git", **attributes)

  test "an app is a Rails app unless it says otherwise, with the settings it always had" do
    assert_equal [ "rails", "/up", true, true ], create.values_at(:app_type, :health_check_path, :migrates, :seeds_needed)
  end

  test "a Node app gets settings that fit it" do
    assert_equal [ "/", false, false ], create(app_type: "node").values_at(:health_check_path, :migrates, :seeds_needed)
  end

  test "a setting that was given is kept, a blank one too" do
    app = create(app_type: "node", health_check_path: "/up", migrates: true)
    assert_equal [ "/up", true ], app.values_at(:health_check_path, :migrates)
    assert_equal "", create(name: "b", app_type: "node", health_check_path: "").health_check_path
  end

  test "changing the type later changes nothing else" do
    app = create
    app.update!(app_type: "node")
    assert_equal [ "/up", true ], app.values_at(:health_check_path, :migrates)
  end

  test "native is for Rails" do
    app = @org.apps.new(name: "web", app_type: "node", deploy_method: "native")
    refute app.valid?
    assert_match(/runs Rails apps/, app.errors[:deploy_method].sole)
  end

  test "an org outside the operator's team cannot mark an app as Conductor itself" do
    _, customer = signed_up_tenant
    app = customer.apps.new(name: "web", self_managed: true)
    refute app.valid?
    assert_predicate app.errors[:self_managed], :any?
    assert_predicate @org.apps.new(name: "conductor", self_managed: true), :valid?
  end

  test "a Node app is not asked for Rails credentials, nor warned about Rails migrations" do
    server = @org.servers.create!(name: "box", ip_address: "192.0.2.4", status: "online")
    app = create(app_type: "node", server: server)
    assert_empty AppReadinessTool.new(user: @user).send(:required_keys, app)
    row = DeployPreflight.new(app).check.checks.find { |check| check.key == :migrations }
    assert_equal :ok, row.status

    rails = create(name: "r", server: server)
    assert_includes AppReadinessTool.new(user: @user).send(:required_keys, rails), "RAILS_MASTER_KEY"
  end
end
