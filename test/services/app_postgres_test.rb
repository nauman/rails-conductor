require "test_helper"

# The first database on a server that has none: nothing to register, no SSH, and the
# app gets the address at its next deploy.
class AppPostgresTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  # Answers like a server with Docker, and remembers what it was asked.
  class FakeSsh
    attr_reader :commands, :error

    def initialize(fail_on: nil, message: "boom", existing: []) = (@commands, @fail_on, @message, @existing = [], fail_on, message, existing)

    def execute_with_status(command)
      sql = command[/echo (\S+) \| base64/, 1]&.then { |encoded| Base64.decode64(encoded) }
      @commands << (sql || command)
      if @fail_on && (sql || command).match?(@fail_on)
        @error = @message
        return { success: false, stdout: "", stderr: @message, output: @message }
      end
      found = sql&.start_with?("SELECT 1") && @existing.any? { |name| sql.include?("'#{name}'") }
      { success: true, stdout: found ? "1\n" : "", stderr: "", output: "" }
    end
  end

  setup do
    user = User.create!(email: "own@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.9", ssh_key: @key,
                                   ssh_user: "deploy", edge_type: "kamal_proxy")
    @app = @org.apps.create!(name: "Shop", server: @server, deploy_method: "docker",
                             repository_url: "https://github.com/x/y.git")
  end

  def own = AppPostgres.new(@app.reload)

  def set_up(ssh = FakeSsh.new)
    SshConnection.stub(:new, ssh) { perform_enqueued_jobs(only: AppPostgresJob) { own.start! } }
    ssh
  end

  test "a new Rails app gets its database, the three beside it, and every URL" do
    assert_nil own.refusal
    ssh = set_up

    database = @app.databases.sole
    assert_equal "active", database.status
    host = "app-#{@app.id}-db"
    assert_equal %w[CABLE_DATABASE_URL CACHE_DATABASE_URL DATABASE_URL QUEUE_DATABASE_URL SOLID_QUEUE_IN_PUMA], @app.deploy_env_pairs.map(&:first)
    assert_equal "postgres://shop:#{database.password}@#{host}:5432/shop_production", @app.deploy_env_pairs.to_h["DATABASE_URL"]
    assert_match %r{@#{host}:5432/shop_production_queue\z}, @app.deploy_env_pairs.to_h["QUEUE_DATABASE_URL"]
    assert_equal @app.deploy_env_pairs.map(&:first) - [ "SOLID_QUEUE_IN_PUMA" ], @app.deploy_secret_keys.sort, "all four hold a password"

    made = ssh.commands.grep(/\ACREATE DATABASE/)
    assert_equal %w[shop_production shop_production_cache shop_production_queue shop_production_cable],
                 made.map { |sql| sql[/DATABASE (\S+) OWNER shop/, 1] }
    run = ssh.commands.grep(/docker run/).sole
    assert_match(/--network kamal/, run)
    assert_no_match(/ -p |--publish/, run, "nothing outside the server can reach it")
  end

  test "an app that is not Rails gets one database and one URL" do
    @app.update!(app_type: "node")
    set_up

    assert_equal %w[DATABASE_URL], @app.reload.deploy_env_pairs.map(&:first)
  end

  test "a URL the operator set wins, and setting one up over it is refused" do
    set_up
    @app.env_variables.create!(key: "CACHE_DATABASE_URL", value: "postgres://elsewhere/cache", secret: true)
    assert_equal "postgres://elsewhere/cache", @app.reload.deploy_env_pairs.to_h["CACHE_DATABASE_URL"]
    assert_equal 1, @app.deploy_env_pairs.count { |key, _| key == "CACHE_DATABASE_URL" }

    @app.env_variables.create!(key: "DATABASE_URL", value: "postgres://elsewhere/main", secret: true)
    assert_equal %w[CACHE_DATABASE_URL DATABASE_URL], @app.reload.deploy_env_pairs.map(&:first)
    assert_match(/already has a DATABASE_URL/, own.refusal)
  end

  test "asking twice makes one" do
    assert_enqueued_jobs(1, only: AppPostgresJob) { 2.times { own.start! } }
    assert_equal 1, @app.databases.count
  end

  test "the job is queued when a worker can already see the record" do
    open_before = ActiveRecord::Base.connection.open_transactions
    AppPostgresJob.stub(:perform_later, ->(_) { assert_equal open_before, ActiveRecord::Base.connection.open_transactions }) { own.start! }
    assert_equal "pending", @app.databases.sole.status
  end

  test "an app with a long name still gets four databases" do
    long = Database.new(name: "#{"a" * 50}_production", companions: Database::RAILS_COMPANIONS)
    assert_equal 3, long.companion_names.map { |name| name.byteslice(0, 63) }.uniq.size
    assert_equal long.companion_names, long.companion_names.map { |name| name.byteslice(0, 63) }
    assert_equal %w[shop_cache], Database.new(name: "shop", companions: %w[cache]).companion_names
  end

  test "a failure says why, and trying again finishes what was half done" do
    set_up(FakeSsh.new(fail_on: /CREATE DATABASE shop_production_queue/, message: "no space left on device"))
    failed = @app.databases.sole
    assert_equal [ "error", "no space left on device" ], [ failed.status, failed.detail ]
    assert_empty @app.reload.deploy_env_pairs, "a database that is not ready is not handed to the app"

    ssh = set_up(FakeSsh.new(existing: %w[shop shop_production shop_production_cache]))
    assert_equal "active", @app.databases.sole.status
    assert_equal 1, ssh.commands.grep(/\AALTER ROLE shop/).size, "the role takes the password that is on record now"
    assert_equal %w[shop_production_queue shop_production_cable], ssh.commands.grep(/\ACREATE DATABASE/).map { |sql| sql[/DATABASE (\S+)/, 1] }
    assert_empty ssh.commands.grep(/DROP/)
  end

  test "a server without Docker says to prepare it" do
    set_up(FakeSsh.new(fail_on: /docker/, message: "bash: line 1: docker: command not found"))

    assert_equal "Docker is not ready on box. Prepare the server first.", @app.databases.sole.detail
  end

  test "a job that died is not in progress for ever" do
    own.start!
    @app.databases.sole.update_columns(updated_at: 1.hour.ago)

    assert_enqueued_jobs(1, only: AppPostgresJob) { own.start! }
    assert_equal 1, @app.databases.count
  end

  test "a new server is prepared first" do
    @server.update!(edge_type: "none")

    assert_match(/Prepare box first/, own.refusal)
  end

  test "an app that runs outside a container cannot reach one" do
    @app.update!(deploy_method: "native")

    assert_match(/runs in a container/, own.refusal)
  end

  test "the second app on the server is not put on the first one's Postgres" do
    set_up
    other = @org.apps.create!(name: "Blog", server: @server, deploy_method: "docker", repository_url: "https://github.com/x/z.git")

    assert_nil other.shared_cluster
    shared = @org.database_clusters.create!(name: "shared", kind: "shared", container_name: "pg", server: @server,
                                            admin_username: "conductor", admin_password: "x", port: 5432)
    assert_equal shared, other.shared_cluster
  end

  test "a shared cluster on another server is out of a container's reach" do
    far = @org.servers.create!(name: "far", status: "online", ip_address: "10.0.0.10")
    cluster = @org.database_clusters.create!(name: "shared", kind: "shared", container_name: "pg", server: far,
                                             admin_username: "conductor", admin_password: "x", port: 5432)
    assert_nil @app.shared_cluster

    @app.update!(deploy_method: "native")
    assert_equal cluster, @app.shared_cluster
  end

  # pg_dumpall is content with whatever is there.
  test "a Postgres that has lost the app's database is not a backup" do
    set_up
    asked = Object.new
    def asked.execute(command) = @command = command
    def asked.output = @command.include?("docker ps") ? "abc123def456" : ""

    in_a_sandbox do |dir|
      command = DatabaseBackup.new(@org.backups.create!(provider: "aws_s3", bucket_name: "dumps", app: @app))
                              .send(:build_dump_command, asked, "#{dir}/dump.gz")
      { docker: 'shift 2; exec "$@"', pg_dumpall: 'echo "everything of $2"',
        psql: 'case "$*" in "-U conductor -d $HAS "*) ;; *) echo "database does not exist" >&2; exit 2 ;; esac' }.each do |tool, body|
        File.write("#{dir}/#{tool}", "#!/bin/sh\n#{body}\n")
        File.chmod(0o755, "#{dir}/#{tool}")
      end
      run = ->(has) { run_shell("bash -o pipefail -c #{Shellwords.escape(command)}", env: { "PATH" => "#{dir}:#{ENV["PATH"]}", "POSTGRES_USER" => "conductor", "HAS" => has }) }

      assert_equal 0, run.("shop_production").last
      assert_equal "everything of conductor\n", Zlib.gunzip(File.binread("#{dir}/dump.gz"))
      _, err, status = run.("shop_production_cache")
      refute_equal 0, status
      assert_match(/does not exist/, err)
    end
  end

  test "an older <slug>-db is not dumped in place of the app's own Postgres that is down" do
    set_up
    asked = Object.new
    def asked.execute(command) = @command = command
    def asked.output = @command.include?("^shop-db$") ? "abc123def456" : ""
    command = DatabaseBackup.new(@org.backups.create!(provider: "aws_s3", bucket_name: "dumps", app: @app)).send(:build_dump_command, asked, "/tmp/x.gz")

    assert_no_match(/shop-db/, command)
    assert_match(%r{pg_dump .*app-#{@app.id}-db:5432/shop_production}, command.delete("\\"))
  end

  test "moving the app makes the same databases on the new server" do
    set_up
    target = @org.servers.create!(name: "target", status: "online", ip_address: "10.0.0.11", ssh_key: @key, ssh_user: "deploy")
    moved = SshConnection.stub(:new, FakeSsh.new) { DedicatedDbProvisioner.new(app: @app.reload, server: target).provision! }

    assert_equal Database::RAILS_COMPANIONS, moved.companions
    assert_includes @app.reload.deploy_env_pairs(server: target).map(&:first), "QUEUE_DATABASE_URL"
  end

  test "the backup takes the whole Postgres, queue included, by the name on record" do
    set_up
    asked = []
    ssh = Object.new
    ssh.define_singleton_method(:execute) { |command| asked << command }
    ssh.define_singleton_method(:output) { "abc123" }
    backup = @app.backups.create!(organization: @org, server: @server, provider: "minio", bucket_name: "dumps")

    command = DatabaseBackup.new(backup).send(:build_dump_command, ssh, "/tmp/x.gz")

    assert_match(/docker exec app-#{@app.id}-db sh -c '.*pg_dumpall/, command)
  end

  test "deleting the database deletes the ones beside it" do
    ssh = FakeSsh.new
    PostgresClusterClient.new(DatabaseCluster.new(container_name: "pg", admin_username: "a", admin_password: "b"), ssh_connection: ssh)
                         .drop_database(name: "shop_production", username: "shop", companions: %w[shop_production_cache])

    assert_equal [ "DROP DATABASE IF EXISTS shop_production_cache", "DROP DATABASE IF EXISTS shop_production", "DROP ROLE IF EXISTS shop" ], ssh.commands
  end

  test "a warning from the server's shell is not an answer" do
    said = "bash: warning: setlocale: LC_ALL: cannot change locale\n"
    ssh = Struct.new(:output) { def execute(_) = nil }
    backup = DatabaseBackup.new(Backup.new(organization: @org, app: @app, server: @server))

    assert_nil backup.send(:running_container, ssh.new(said), [ "app-1-db" ])
    assert_equal "app-1-db", backup.send(:running_container, ssh.new("#{said}0a1b2c3d4e5f\n"), [ "app-1-db" ])
    assert_equal "7369", backup.send(:last_line, ssh.new("#{said}7369\n"))
  end

  test "a run that fails after the dump leaves no copy of the database on the server" do
    set_up
    ran = []
    ssh = Object.new
    ssh.define_singleton_method(:error) { nil }
    ssh.define_singleton_method(:output) { "4096" }
    ssh.define_singleton_method(:execute) { |command| ran << command }
    ssh.define_singleton_method(:execute_with_status) do |command, input: nil|
      ran << command
      { success: !command.include?("s3 cp"), output: "", stdout: "", stderr: "no route" }
    end
    credential = @org.credentials.create!(name: "store", provider: "aws", api_key: "k", api_secret: "s", endpoint: "http://127.0.0.1:9000")
    backup = @app.backups.create!(organization: @org, server: @server, provider: "minio", bucket_name: "dumps", credential: credential)

    assert_not DatabaseBackup.new(backup, ssh: ssh).run!
    assert_match(/no route/, backup.runs.last.error_message)
    assert_match(%r{\Arm -f /tmp/shop_shop_\S+\.sql\.gz\z}, ran.last)
  end

  test "its jobs run in the app, unless the operator says otherwise" do
    set_up
    assert_equal "true", @app.reload.deploy_env_pairs.to_h["SOLID_QUEUE_IN_PUMA"]

    @app.env_variables.create!(key: "SOLID_QUEUE_IN_PUMA", value: "false")
    assert_not_includes @app.reload.deploy_env_pairs.map(&:first), "SOLID_QUEUE_IN_PUMA", "Puma takes any value for a yes"

    @app.env_variables.destroy_all
    @app.update!(deploy_method: "kamal")
    assert_not_includes @app.reload.deploy_env_pairs.map(&:first), "SOLID_QUEUE_IN_PUMA", "a kamal app names its own worker"
  end
end
