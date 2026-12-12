require "test_helper"

# Three warnings repeated on every deploy of an app that had already answered
# them, or that could not be acted on: a seed ledger for an app with no seeds, a
# build venue nobody could choose from the tool surface, and "needs attention"
# with no word on what. Each now either goes quiet once answered, or says what
# it found.
class DeployPreflightNoiseTest < ActiveSupport::TestCase
  setup do
    user = User.create!(email: "pfn@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "192.0.2.10",
                                   last_audit_status: "secure", last_audit_at: Time.current)
    @app = @org.apps.create!(name: "App", server: @server, deploy_method: "kamal",
                             repository_url: "https://github.com/x/y")
  end

  def row(key) = DeployPreflight.new(@app.reload).check.checks.find { |c| c.key == key }

  test "an app that declares no deploy seeds is ok, not warned about an empty ledger" do
    @app.update!(seeds_needed: false)

    assert_equal :ok, row(:seeds).status
    assert_match(/no deploy seeds/, row(:seeds).detail)
  end

  test "an app with no seeds still blocks on a failed seed run someone recorded" do
    @app.update!(seeds_needed: false)
    @app.seed_applications.create!(status: "failed", applied_at: Time.current)

    assert_equal :fail, row(:seeds).status
  end

  test "an app that has chosen its build venue is ok" do
    @app.update_columns(build_venue: nil)
    assert_equal :warn, row(:venue).status
    @app.update!(build_venue: "control")
    assert_equal :ok, row(:venue).status
  end

  test "an audit that needs attention names what it found and where to read it" do
    @server.record_audit!(:attention, findings: [
      ServerAudit::Check.new(key: :ufw, label: "Firewall", status: :warn, detail: "ufw inactive"),
      ServerAudit::Check.new(key: :ssh_root, label: "SSH root login", status: :ok, detail: "disabled")
    ])

    detail = row(:audit).detail
    assert_equal :warn, row(:audit).status
    assert_includes detail, "Firewall: ufw inactive"
    refute_includes detail, "SSH root login", "a passing check is not a finding"
    assert_includes detail, "conductor_server action=audit server_id=#{@server.id}"
  end

  test "an attention grade with no stored findings says so, rather than inventing one" do
    @server.update_columns(last_audit_status: "attention", last_audit_findings: nil)

    assert_match(/findings were not recorded/, row(:audit).detail)
  end

  test "a configured migrate_command is reported as a pre-swap migration" do
    @app.update!(migrate_command: "bin/migrate")
    @app.migration_env_variables.create!(key: "MIGRATOR_DATABASE_URL", value: "x")

    assert_equal :ok, row(:migrations).status
    assert_includes row(:migrations).detail, "bin/migrate"
    assert_match(/before traffic/, row(:migrations).detail)
    assert_includes row(:migrations).detail, "1 migration-only secret"
  end

  test "a native app with a migrate_command is told it does not run there" do
    @app.update!(deploy_method: "native", migrate_command: "bin/migrate")

    assert_equal :warn, row(:migrations).status
  end
end
