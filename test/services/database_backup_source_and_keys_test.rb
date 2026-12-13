require "test_helper"

# Four nightly backups failed on 12-13 Dec for two reasons. Three apps had no
# reachable database (stopped, or keeping none), and the dump fell through to the
# HOST's postgres socket: `role "deploy" does not exist` on a box with a host
# postgres, "No such file or directory" elsewhere. One app's backup pointed at a
# Cloudflare API token, which has no S3 secret, so the upload failed after the dump.
class DatabaseBackupSourceAndKeysTest < ActiveSupport::TestCase
  setup do
    @user = User.create!(email: "src@example.com")
    @org = Organization.create_for(@user, name: "Acme")
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.5")
    @keys = @org.credentials.create!(name: "r2 keys", provider: "cloudflare", api_key: "AK", api_secret: "SK",
                                     verified_at: Time.current)
  end

  def app(slug, method)
    @org.apps.create!(name: slug.capitalize, slug: slug, server: @server, deploy_method: method,
                      repository_url: "https://github.com/x/#{slug}.git")
  end

  def backup_for(app, credential: @keys)
    @org.backups.create!(app: app, server: @server, provider: "cloudflare_r2", bucket_name: "bk-backups",
                         status: "pending", credential: credential, enabled: true)
  end

  # An ssh fake answering `docker ps` for the named containers only, and nothing else.
  def ssh_with(running)
    ssh = Object.new
    ssh.define_singleton_method(:execute) do |cmd|
      @o = running.find { |name| cmd.include?("name=^#{name}$") } ? "abc123\n" : ""
      true
    end
    ssh.define_singleton_method(:output) { @o }
    ssh
  end

  def dump_command(app, running: [])
    app.define_singleton_method(:derived_database_url) { |*| nil }
    DatabaseBackup.new(backup_for(app)).send(:build_dump_command, ssh_with(running), "/tmp/x.sql.gz")
  end

  test "a stopped kamal app is dumped from its postgres accessory, <service>-postgres" do
    kamal = app("notes", "kamal")
    svc = kamal.kamal_service_candidates.first

    cmd = dump_command(kamal, running: [ "#{svc}-postgres" ])

    assert_includes cmd, "docker exec #{svc}-postgres"
    assert_includes cmd, "pg_dumpall"
  end

  test "a <service>-db accessory counts too, and <slug>-db still wins first" do
    kamal = app("ledger", "kamal")
    svc = kamal.kamal_service_candidates.first

    assert_includes dump_command(kamal, running: [ "#{svc}-db" ]), "docker exec #{svc}-db"
    assert_includes dump_command(kamal, running: [ "ledger-db", "#{svc}-postgres" ]), "docker exec ledger-db"
  end

  test "an app that names its own database is dumped from that, not a leftover accessory" do
    kamal = app("moved", "kamal")
    svc = kamal.kamal_service_candidates.first
    kamal.define_singleton_method(:derived_database_url) { |*| "postgres://u:p@shared-pg:5432/moved" }
    cmd = DatabaseBackup.new(backup_for(kamal)).send(:build_dump_command, ssh_with([ "#{svc}-postgres" ]), "/tmp/x.sql.gz")

    assert_includes cmd, "shared-pg:5432/moved"
    refute_includes cmd, "docker exec"
  end

  test "a stopped app's DATABASE_URL stored in Conductor beats a leftover accessory" do
    kamal = app("stored", "kamal")
    svc = kamal.kamal_service_candidates.first
    kamal.env_variables.create!(key: "DATABASE_URL", value: "postgres://u:p@new-pg:5432/stored", secret: true)

    cmd = dump_command(kamal, running: [ "#{svc}-postgres" ])

    assert_includes cmd, "new-pg:5432/stored"
    refute_includes cmd, "docker exec"
  end

  test "a running app's live DSN beats a stored DATABASE_URL not yet deployed" do
    kamal = app("live", "kamal")
    kamal.define_singleton_method(:derived_database_url) { |*| nil }
    kamal.env_variables.create!(key: "DATABASE_URL", value: "postgres://u:p@next-pg:5432/live", secret: true)
    ssh = Object.new
    ssh.define_singleton_method(:execute) do |cmd|
      @o = if cmd.include?("printenv DATABASE_URL") then "postgres://u:p@old-pg:5432/live\n"
           elsif cmd.start_with?("echo ") then "c0ffee\n"
           else "" end
      true
    end
    ssh.define_singleton_method(:output) { @o }

    url = DatabaseBackup.new(backup_for(kamal)).send(:resolve_database_url, ssh)

    assert_equal "postgres://u:p@old-pg:5432/live", url
  end

  test "a running app whose DSN cannot be read gets no URL, not the stored one" do
    kamal = app("mute", "kamal")
    kamal.define_singleton_method(:derived_database_url) { |*| nil }
    kamal.env_variables.create!(key: "DATABASE_URL", value: "postgres://u:p@next-pg:5432/mute", secret: true)
    ssh = Object.new
    ssh.define_singleton_method(:execute) { |cmd| @o = cmd.start_with?("echo ") ? "c0ffee\n" : ""; true }
    ssh.define_singleton_method(:output) { @o }

    assert_nil DatabaseBackup.new(backup_for(kamal)).send(:resolve_database_url, ssh)
  end

  test "a running app whose DSN cannot be read is not dumped from an accessory" do
    kamal = app("busy", "kamal")
    svc = kamal.kamal_service_candidates.first
    kamal.define_singleton_method(:derived_database_url) { |*| nil }
    ssh = ssh_with([ "#{svc}-postgres" ])
    plain = ssh.method(:execute)
    ssh.define_singleton_method(:execute) { |cmd| cmd.start_with?("echo ") ? (@o = "c0ffee\n"; true) : plain.call(cmd) }

    assert_nil DatabaseBackup.new(backup_for(kamal)).send(:build_dump_command, ssh, "/tmp/x.sql.gz")
  end

  test "an accessory is matched on the exact service name, never the separator-stripped one" do
    kamal = @org.apps.create!(name: "My app", slug: "my-app", server: @server, deploy_method: "kamal",
                              repository_url: "https://github.com/x/my-app.git")
    stripped = kamal.kamal_service_candidates.last
    skip "service name has no separator" if stripped == kamal.kamal_service

    assert_nil dump_command(kamal, running: [ "#{stripped}-db", "#{stripped}-postgres" ])
  end

  test "a kamal app running under its normalised service label is not treated as stopped" do
    kamal = app("adopted", "kamal")
    kamal.define_singleton_method(:derived_database_url) { |*| nil }
    kamal.env_variables.create!(key: "DATABASE_URL", value: "postgres://u:p@next-pg:5432/adopted", secret: true)
    last = kamal.kamal_service_candidates.last
    ssh = Object.new
    ssh.define_singleton_method(:execute) do |cmd|
      @o = cmd.start_with?("echo ") && cmd.include?("label=service=#{last} ") && !cmd.include?("role=web") ? "c0ffee\n" : ""
      true
    end
    ssh.define_singleton_method(:output) { @o }

    assert_nil DatabaseBackup.new(backup_for(kamal)).send(:resolve_database_url, ssh)
  end

  test "a native app never takes the stored-URL fallback; it keeps the host env" do
    native = app("hostapp", "native")
    native.env_variables.create!(key: "DATABASE_URL", value: "postgres://u:p@next-pg:5432/h", secret: true)

    assert_equal %(pg_dump "$DATABASE_URL" | gzip > /tmp/x.sql.gz), dump_command(native)
  end

  test "a containerised app with no database source never falls back to the host's postgres" do
    assert_nil dump_command(app("quiet", "kamal"))
    assert_nil dump_command(app("memo", "docker"))
  end

  test "a native app still dumps the host DATABASE_URL" do
    cmd = dump_command(app("hosted", "native"))
    assert_equal %(pg_dump "$DATABASE_URL" | gzip > /tmp/x.sql.gz), cmd
  end

  test "run! with no database source fails naming the pause action, before any dump runs" do
    kamal = app("idle", "kamal")
    kamal.define_singleton_method(:derived_database_url) { |*| nil }
    backup = backup_for(kamal)
    ran = []
    ssh = ssh_with([])
    ssh.define_singleton_method(:execute_with_status) { |cmd| ran << cmd; { success: true, output: "", stderr: "" } }
    prereq = Struct.new(:ok?, :installed?, :detail).new(true, false, "aws present")
    backup.server.define_singleton_method(:ssh_configured?) { true }
    BackupPrerequisites.stub(:new, ->(*, **) { Struct.new(:ensure!).new(prereq) }) do
      service = DatabaseBackup.new(backup, ssh: ssh)
      refute service.run!
      assert_match(/No database found for Idle/, service.error)
      assert_match(/backup_config enabled=false/, service.error)
    end
    assert_empty ran.grep(/pg_dump/)
    assert_equal "failed", backup.reload.status
  end

  test "a credential with no S3 secret fails before the dump, naming the repoint action" do
    token = @org.credentials.create!(name: "cf api token", provider: "cloudflare", api_key: "TOKEN", verified_at: Time.current)
    backup = backup_for(app("pad", "kamal"), credential: token)
    service = DatabaseBackup.new(backup, ssh: ssh_with([]))
    refute service.run!
    assert_match(/has no S3 access key and secret/, service.error)
    assert_match(/backup_config credential_id/, service.error)
  end

  test "new backups pick a credential with S3 keys, never a bare API token" do
    @keys.destroy!
    @org.credentials.create!(name: "a token", provider: "cloudflare", api_key: "TOKEN", verified_at: Time.current)
    keys = @org.credentials.create!(name: "z keys", provider: "cloudflare", api_key: "AK2", api_secret: "SK2",
                                    verified_at: Time.current)

    assert_equal keys, BackupDefaults.new(app("fresh", "kamal")).send(:storage_credential)
  end
end
