require "test_helper"

# A migration-only secret (a schema-owner database URL) must reach the pre-swap
# migration and NOTHING else. The point of a runtime/migrator role split is that
# the serving container never holds the credential that can change the schema —
# so every runtime reader of an app's env must be blind to it by construction,
# not by each one remembering to filter.
class MigrationEnvVariableTest < ActiveSupport::TestCase
  setup do
    user = User.create!(email: "mig@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "192.0.2.10")
    @app = @org.apps.create!(name: "Appone", slug: "appone", server: @server, deploy_method: "kamal")
    @app.env_variables.create!(key: "DATABASE_URL", value: "postgres://runtime@db/app", secret: true)
    @app.migration_env_variables.create!(key: "MIGRATOR_DATABASE_URL", value: "postgres://owner:pw@db/app")
  end

  test "a migration-only key is invisible to every runtime reader" do
    assert_equal [ "DATABASE_URL" ], @app.env_variables.map(&:key)
    refute @app.env_hash.key?("MIGRATOR_DATABASE_URL")
    refute(@app.deploy_env_pairs.any? { |k, _| k == "MIGRATOR_DATABASE_URL" })
    refute_includes @app.deploy_secret_keys, "MIGRATOR_DATABASE_URL"
    refute_includes KamalEnvWriter.secrets_content(@app).to_s, "owner:pw"
  end

  test "the migration env is the runtime env plus the migration-only keys" do
    env = @app.migration_env

    assert_equal "postgres://runtime@db/app", env["DATABASE_URL"]
    assert_equal "postgres://owner:pw@db/app", env["MIGRATOR_DATABASE_URL"]
  end

  test "a migration-only key is always secret, whatever the caller asked for" do
    var = @app.migration_env_variables.create!(key: "MIGRATOR_QUEUE_DATABASE_URL", value: "x", secret: false)

    assert var.secret?
    assert_equal "••••••••", var.masked_value
  end

  test "one key cannot exist in both scopes" do
    dup = @app.migration_env_variables.build(key: "DATABASE_URL", value: "y")

    refute dup.valid?
  end

  test "destroying the app removes its migration-only keys too" do
    assert_difference -> { EnvVariable.count }, -2 do
      @app.destroy
    end
  end
end
