require "test_helper"

class UpdateAppDeploySettingsTest < ActiveSupport::TestCase
  setup do
    @user = User.create!(email: "uads@example.com", admin: true)
    @org = Organization.create_for(@user, name: "Acme")
    @app = @org.apps.create!(name: "Appone", slug: "appone", deploy_method: "kamal")
  end

  def update(input) = ConductorAppTool.new(user: @user).call(input.merge("action" => "update", "app_id" => @app.id))

  test "an app records its migration command, that it has no seeds, and where it builds" do
    res = update("migrate_command" => "bin/migrate", "seeds_needed" => false, "build_venue" => "control")

    assert res.success?, res.error
    @app.reload
    assert_equal "bin/migrate", @app.migrate_command
    refute @app.seeds_needed?
    assert_equal "control", @app.build_venue
  end

  test "a malformed migration command is refused" do
    res = update("migrate_command" => "bin/migrate 'oops")

    refute res.success?
    assert_nil @app.reload.migrate_command
  end

  test "an unknown build venue is refused" do
    refute update("build_venue" => "somewhere").success?
  end
end
