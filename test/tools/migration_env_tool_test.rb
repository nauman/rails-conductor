require "test_helper"

class MigrationEnvToolTest < ActiveSupport::TestCase
  setup do
    @user = User.create!(email: "me@example.com", admin: true)
    @org = Organization.create_for(@user, name: "Acme")
    @app = @org.apps.create!(name: "Appone", slug: "appone", deploy_method: "kamal")
  end

  def config(input) = ConductorAppConfigTool.new(user: @user).call(input.merge("app_id" => @app.id))

  test "set_env with scope migration stores a migration-only secret the runtime never sees" do
    res = config("action" => "set_env", "key" => "MIGRATOR_DATABASE_URL", "value" => "postgres://o:p@db/x",
                 "scope" => "migration")

    assert res.success?, res.error
    assert_equal "migration", res.value[:scope]
    assert res.value[:secret]
    refute_includes res.value.values.map(&:to_s).join, "o:p@db", "the value must never be echoed back"
    assert_equal [ "MIGRATOR_DATABASE_URL" ], @app.migration_env_variables.map(&:key)
    assert_empty @app.env_variables
  end

  test "set_env without scope is unchanged: a runtime variable" do
    res = config("action" => "set_env", "key" => "FOO", "value" => "bar")

    assert_equal "runtime", res.value[:scope]
    assert_equal [ "FOO" ], @app.env_variables.map(&:key)
  end

  test "an unknown scope is refused rather than defaulted" do
    res = config("action" => "set_env", "key" => "FOO", "value" => "bar", "scope" => "everywhere")

    refute res.success?
  end

  test "unset_env with scope migration removes the migration-only key" do
    @app.migration_env_variables.create!(key: "MIGRATOR_DATABASE_URL", value: "x")

    res = config("action" => "unset_env", "key" => "MIGRATOR_DATABASE_URL", "scope" => "migration")

    assert res.value[:deleted]
    assert_empty @app.migration_env_variables.reload
  end
end
