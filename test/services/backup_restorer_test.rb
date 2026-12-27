require "test_helper"
require_relative "../support/postgres_host"

# Runs the whole restore, as rendered, against real Postgres servers.
class BackupRestorerTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    skip "needs the Postgres server programs" unless PostgresHost::BIN

    user = User.create!(email: "owner@example.com")
    @org = Organization.create_for(user, name: "Acme")
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.1", ssh_key: key, ssh_user: "deploy")
    @app = @org.apps.create!(name: "Shop", slug: "shop", server: server, deploy_method: "docker", database_mode: "dedicated",
                             status: "running", repository_url: "https://github.com/x/y.git")
    @live = @app.dedicated_db_container_name
    cluster = @org.database_clusters.create!(name: @live, container_name: @live, server: server, kind: "dedicated",
                                             admin_username: "conductor", admin_password: "pw", port: 5432)
    @db = cluster.databases.create!(organization: @org, app: @app, name: "shop_production", username: "shop", password: "pw",
                                    status: "active", companions: %w[queue], created_at: 2.days.ago)
    credential = @org.credentials.create!(name: "s", provider: "object_storage", storage_vendor: "wasabi", region: "us-east-1",
                                          bucket_name: "acme-backups", api_key: "K", api_secret: "S", verified_at: Time.current)
    @backup = @org.backups.create!(app: @app, server: server, credential: credential, enabled: true, retention_days: 14)
    @run = @backup.runs.create!(trigger: "manual", status: "completed", dispatched_at: 1.day.ago, size_bytes: 5_000,
                                object_key: "shop/shop_1.sql.gz", bucket_name: "acme-backups")

    @host = PostgresHost.new
  end

  def start_shop
    prepare_shop unless File.exist?("#{PostgresHost.fresh}/shop")
    assert @host.start(@live, superuser: "shop")[:success]
    FileUtils.mkdir_p(File.dirname(dump))
    FileUtils.cp("#{PostgresHost.fresh}/shop.sql.gz", dump)
  end

  # One order in the dump, three in the live database.
  def prepare_shop
    assert @host.start(@live, superuser: "conductor")[:success]
    sql "postgres", "CREATE ROLE shop LOGIN PASSWORD 'pw' CREATEDB"
    %w[shop_production shop_production_queue].each { |name| sql "postgres", "CREATE DATABASE #{name} OWNER shop" }
    sql "shop_production", "CREATE TABLE orders (id serial PRIMARY KEY, note text); INSERT INTO orders (note) VALUES ('it''s one')", user: "shop"
    sql "shop_production_queue", "CREATE TABLE jobs (id int)", user: "shop"
    assert @host.sh("docker exec #{@live} pg_dumpall -U conductor | gzip > #{PostgresHost.fresh}/shop.sql.gz")[:success]
    sql "shop_production", "INSERT INTO orders (note) VALUES ('two'), ('three')", user: "shop"
    assert @host.save_as(@live, "shop")[:success]
    @host.sh("docker rm -f #{@live}")
  end

  teardown { @host&.close }

  def dump = "#{@host.dir}/bucket/acme-backups/#{@run.object_key}"
  def sql(database, statement, **options) = @host.sql(@live, database, statement, **options)
  def orders = sql("shop_production", "SELECT count(*) FROM orders", user: "shop").to_i
  def databases = sql("postgres", "SELECT datname FROM pg_database WHERE datname LIKE 'shop%' ORDER BY 1").split

  def restore!
    restore = BackupRestorer.start!(@run, user: nil)
    BackupRestorer.new(restore, ssh: @host).run!
    restore.reload
  end

  def assert_untouched(restore)
    assert_equal "failed", restore.status, restore.detail
    assert_equal 3, orders
    assert_equal %w[shop_production shop_production_queue], databases
    assert_equal [ @live ], @host.containers, "the throwaway Postgres is gone"
    assert_equal [ @live ], @host.volumes, "and so is its copy of the data"
    assert_empty Dir["/tmp/conductor-restore-#{restore.id}*"]
  end

  test "the app gets the dump's data, and can switch back and forth" do
    start_shop
    # An app that holds a connection, as every running one does.
    held = Open3.popen3({ "PGHOST" => "#{@host.dir}/#{@live}/sock" }, "#{PostgresHost::BIN}/psql", "-U", "shop", "-d", "shop_production",
                        "-c", "select pg_sleep(30)")
    sleep 0.3
    restore = nil
    assert_enqueued_with(job: RestartAppJob, args: [ @app.id ]) { restore = restore! }

    assert_equal "completed", restore.status, restore.detail
    assert_equal 1, orders
    assert_equal "shop", sql("postgres", "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = 'shop_production'")
    sql "shop_production", "INSERT INTO orders (note) VALUES ('after')", user: "shop"
    assert_equal [ @live ], @host.containers
    assert_empty Dir["/tmp/conductor-restore-#{restore.id}*"]

    kept = restore.previous_database
    assert_includes databases, kept
    all = @host.sh("docker exec #{@live} pg_dumpall -U conductor")[:stdout]
    refute_includes all, kept, "the copy does not go into later backups"
    assert_includes all, "CREATE DATABASE shop_production_queue"

    BackupRestorer.new(restore, ssh: @host).switch_to_copy!
    assert_equal [ "undone", 3 ], [ restore.reload.status, orders ]
    BackupRestorer.new(restore, ssh: @host).switch_to_copy!
    assert_equal [ "completed", 2 ], [ restore.reload.status, orders ]

    BackupRestorer.new(restore, ssh: @host).delete_copy!
    assert_equal %w[shop_production shop_production_queue], databases
    assert_raises(BackupRestorer::Failed) { BackupRestorer.new(restore.reload, ssh: @host).switch_to_copy! }
  ensure
    held&.first(3)&.each(&:close)
  end

  test "a damaged dump changes nothing" do
    start_shop
    File.binwrite(dump, File.binread(dump)[0, 300])
    restore = restore!
    assert_untouched restore
    assert_match(/damaged.*live database was not changed/, restore.detail)
  end

  # psql goes on after it and ends well, with an empty table.
  test "a dump with an error in a table's data changes nothing" do
    start_shop
    text = Zlib.gunzip(File.binread(dump))
    assert text.sub!(/^1\tit's one$/, "one\tit's one")
    File.binwrite(dump, Zlib.gzip(text))
    restore = restore!
    assert_untouched restore
    assert_match(/invalid input syntax for type integer/, restore.detail)
  end

  test "a superuser that both servers have is no error" do
    start_shop
    File.binwrite(dump, Zlib.gzip("CREATE ROLE postgres;\n#{Zlib.gunzip(File.binread(dump))}"))
    assert_equal "completed", restore!.status
  end

  test "a dump that does not hold this database changes nothing" do
    start_shop
    sql "postgres", "CREATE DATABASE elsewhere"
    assert @host.sh("docker exec #{@live} pg_dump -U conductor --create elsewhere | gzip > #{dump}")[:success]
    restore = restore!
    sql "postgres", "DROP DATABASE elsewhere"
    assert_untouched restore
  end

  test "a copy that fails halfway is removed" do
    start_shop
    @host.before = ->(command) { sql("postgres", "ALTER ROLE shop RENAME TO shop2") if command.include?("single-transaction") }
    restore = restore!
    @host.before = nil
    sql "postgres", "ALTER ROLE shop2 RENAME TO shop"
    assert_untouched restore
  end

  test "a switch whose answer is lost is settled by asking Postgres" do
    start_shop
    client = PostgresClusterClient.new(@db.database_cluster, ssh_connection: @host)
    real = client.method(:swap_databases)
    client.define_singleton_method(:swap_databases) { |**names| real.call(**names) && raise(PostgresClusterClient::Error, "connection lost") }
    restore = BackupRestorer.start!(@run, user: nil)
    BackupRestorer.new(restore, ssh: @host, client: client).run!
    assert_equal [ "completed", 1 ], [ restore.reload.status, orders ]
  end

  # A restore, whose kept copy holds the three orders.
  def restored
    start_shop
    restore!.tap { |restore| assert_equal "completed", restore.status, restore.detail }
  end

  def client_whose(method, &answer)
    PostgresClusterClient.new(@db.database_cluster, ssh_connection: @host).tap do |client|
      real = client.method(method)
      client.define_singleton_method(method) { |*args, **names| answer.call(-> { names.any? ? real.call(**names) : real.call(*args) }) }
    end
  end

  test "switching to the copy finds it again after an answer that was lost" do
    restore = restored
    lost = client_whose(:swap_databases) { |real| real.call; raise PostgresClusterClient::Error, "connection lost" }
    BackupRestorer.new(restore, ssh: @host, client: lost).switch_to_copy!
    assert_equal [ "undone", 3, "shop_production_after_#{restore.id}" ], [ restore.reload.status, orders, restore.previous_database ]

    # Nor could Postgres be asked: the record has the old name, and the next click finds the new one.
    def lost.database_names = @asked ? raise(PostgresClusterClient::Error, "no answer") : (@asked = true; super)
    assert_raises(BackupRestorer::Failed) { BackupRestorer.new(restore, ssh: @host, client: lost).switch_to_copy! }
    assert_equal [ "undone", 1, "shop_production_after_#{restore.id}" ], [ restore.reload.status, orders, restore.previous_database ]
    BackupRestorer.new(restore, ssh: @host).switch_to_copy!
    assert_equal [ "undone", 3 ], [ restore.reload.status, orders ]
  end

  test "a kept copy that is not the one somebody was shown is not deleted" do
    restore = restored
    BackupRestorer.new(restore, ssh: @host).switch_to_copy!
    # Switched again, and nobody heard of it: the copy with the three orders has the other name.
    lost = client_whose(:swap_databases) { |real| real.call; raise PostgresClusterClient::Error, "connection lost" }
    def lost.database_names = @asked ? raise(PostgresClusterClient::Error, "no answer") : (@asked = true; super)
    assert_raises(BackupRestorer::Failed) { BackupRestorer.new(restore, ssh: @host, client: lost).switch_to_copy! }
    shown = restore.reload.kept_copy

    error = assert_raises(BackupRestorer::Failed) { BackupRestorer.new(restore, ssh: @host).delete_copy!(shown) }
    assert_match(/Nothing was deleted/, error.message)
    kept = "shop_production_before_#{restore.id}"
    assert_equal [ "completed", kept ], [ restore.reload.status, restore.previous_database ]
    assert_includes databases, kept

    # A page from before somebody else's switch.
    assert_raises(BackupRestorer::Failed) { BackupRestorer.new(restore, ssh: @host).delete_copy!(shown) }
    BackupRestorer.new(restore, ssh: @host).delete_copy!(restore.reload.kept_copy)
    assert_equal %w[shop_production shop_production_queue], databases
  end

  test "a kept copy with the name somebody was shown, but other data, is not deleted" do
    restore = restored
    shown = restore.kept_copy
    2.times { BackupRestorer.new(restore, ssh: @host).switch_to_copy! }
    assert_equal shown.split.first, restore.reload.previous_database
    assert_raises(BackupRestorer::Failed) { BackupRestorer.new(restore, ssh: @host).delete_copy!(shown) }
    assert_includes databases, restore.reload.previous_database
  end

  test "a switch or a deletion holds off everything else, and one that fails gives way again" do
    restore = restored
    meanwhile = []
    busy = client_whose(:drop_copy) do |real|
      again = BackupRestorer.new(BackupRestore.find(restore.id), ssh: @host)
      meanwhile << assert_raises(BackupRestorer::Failed) { again.switch_to_copy! }.message
      meanwhile << assert_raises(BackupRestorer::Failed) { BackupRestorer.start!(@run, user: nil) }.message
      meanwhile << Backup.find(@backup.id).begin_run!
      raise PostgresClusterClient::Error, "refused"
    end
    assert_raises(BackupRestorer::Failed) { BackupRestorer.new(restore, ssh: @host, client: busy).delete_copy! }
    assert_match(/no kept copy/, meanwhile[0])
    assert_match(/already running/, meanwhile[1])
    assert_equal false, meanwhile[2]
    assert_equal [ "completed", "shop_production_before_#{restore.id}" ], [ restore.reload.status, restore.previous_database ]

    BackupRestorer.new(restore, ssh: @host).delete_copy!
    assert_nil restore.reload.previous_database
    assert_equal "completed", restore.status
  end

  test "a switch whose process died stops blocking in minutes, and the copy is found" do
    restore = restored
    restore.update_columns(status: "running", step: "switching databases", updated_at: 16.minutes.ago,
                           previous_database: "shop_production_after_#{restore.id}")
    BackupRestore.reap_stale
    BackupRestorer.new(restore.reload, ssh: @host).sweep!
    assert_equal [ "failed", "shop_production_before_#{restore.id}" ], [ restore.reload.status, restore.previous_database ]
    BackupRestorer.new(restore, ssh: @host).switch_to_copy!
    assert_equal [ "undone", 3 ], [ restore.reload.status, orders ]
  end

  test "a backup that was asked for before a restore waits for it" do
    BackupRestorer.start!(@run, user: nil)
    waiting = @backup.record_dispatch!(trigger: "scheduled")
    assert_enqueued_with(job: BackupJob, args: [ @backup.id, waiting.id ]) { BackupJob.perform_now(@backup.id, waiting.id) }
    assert_equal "dispatched", waiting.reload.status

    # The restore can also begin after the job looked.
    looked = BackupRestore.method(:active)
    first = true
    BackupRestore.stub(:active, -> { first ? (first = false) || BackupRestore.none : looked.call }) do
      assert_enqueued_with(job: BackupJob, args: [ @backup.id, waiting.id ]) { BackupJob.perform_now(@backup.id, waiting.id) }
    end
    assert_equal [ "dispatched", "pending" ], [ waiting.reload.status, @backup.reload.status ]

    backup = DatabaseBackup.new(@backup, run: waiting, ssh: @host)
    assert_not backup.run!
    assert_match(/restore .* is running/i, waiting.reload.error_message)
    assert_equal "pending", @backup.reload.status, "nothing is said about the backups it has"
    assert_empty @host.commands
  end

  test "a switch that was refused leaves the live database in place" do
    start_shop
    client = PostgresClusterClient.new(@db.database_cluster, ssh_connection: @host)
    client.define_singleton_method(:swap_databases) { |**| raise PostgresClusterClient::Error, "refused" }
    restore = BackupRestorer.start!(@run, user: nil)
    BackupRestorer.new(restore, ssh: @host, client: client).run!
    assert_untouched restore.reload
    assert_nil restore.previous_database
  end

  test "it needs room on the disk before it writes anything" do
    start_shop
    @run.update!(size_bytes: 500.terabytes)
    restore = restore!
    assert_match(/free disk space/, restore.detail)
    assert @host.commands.none? { |command| command.include?("aws") }
  end

  test "one at a time, and not during a deploy or a backup" do
    BackupRestorer.start!(@run, user: nil)
    assert_match(/already running/, assert_raises(BackupRestorer::Failed) { BackupRestorer.start!(@run, user: nil) }.message)
    BackupRestore.update_all(status: "failed")

    deployment = @app.deployments.create!(server: @app.server, status: "building", deploy_method: "docker")
    assert_match(/being deployed/, assert_raises(BackupRestorer::Failed) { BackupRestorer.start!(@run, user: nil) }.message)
    deployment.update!(status: "failed")

    @backup.update!(status: "running", last_run_at: Time.current)
    assert_match(/being made/, assert_raises(BackupRestorer::Failed) { BackupRestorer.start!(@run, user: nil) }.message)

    # Two at once share that status, and the first one to end it says completed.
    @backup.update!(status: "completed")
    second = @backup.runs.create!(trigger: "manual", status: "running", dispatched_at: Time.current, started_at: 1.minute.ago)
    assert_match(/being made/, assert_raises(BackupRestorer::Failed) { BackupRestorer.start!(@run, user: nil) }.message)
    second.update!(started_at: 2.hours.ago)

    # The first ends between the start of the second and its first query.
    third = @backup.runs.create!(trigger: "manual", status: "dispatched", dispatched_at: Time.current)
    @backup.begin_run!(third)
    @backup.update!(status: "completed")
    assert_match(/being made/, assert_raises(BackupRestorer::Failed) { BackupRestorer.start!(@run, user: nil) }.message)
    third.update!(status: "failed")
    assert BackupRestorer.start!(@run, user: nil), "its process is gone"
  end

  test "the room it asks for counts the databases beside the main one" do
    start_shop
    before = PostgresClusterClient.new(@db.database_cluster, ssh_connection: @host).sizes("shop_production")
    sql "shop_production_queue", "CREATE TABLE big AS SELECT repeat(md5(g::text), 40) AS filler FROM generate_series(1, 5000) g", user: "shop"
    after = PostgresClusterClient.new(@db.database_cluster, ssh_connection: @host).sizes("shop_production")
    assert_operator after.first - before.first, :>, 1.megabyte
    assert_kind_of Integer, after.second
  end

  test "a check of the load that could not be made is not a clean load" do
    start_shop
    File.write("#{@host.dir}/grep", "#!/bin/sh\nexit 2\n")
    File.chmod(0o755, "#{@host.dir}/grep")
    assert_untouched restore!
  end

  test "an interrupted one is cleared from the server and stops blocking" do
    start_shop
    restore = BackupRestorer.start!(@run, user: nil)
    restore.update_columns(status: "running", step: "copying it next to the live database", updated_at: 13.hours.ago)
    sql "postgres", "CREATE DATABASE #{restore.incoming_name}"
    @host.start("conductor-restore-#{restore.id}", superuser: "postgres")

    assert_enqueued_with(job: BackupRestoreJob, args: [ restore.id ]) { BackupRestore.reap_stale }
    BackupRestorer.new(restore.reload, ssh: @host).sweep!
    assert_untouched restore
  end

  test "only dumps of this database, in this bucket, within the retention window" do
    older = @backup.runs.create!(trigger: "manual", status: "completed", dispatched_at: 3.days.ago, size_bytes: 5_000, object_key: "a")
    elsewhere = @backup.runs.create!(trigger: "manual", status: "completed", dispatched_at: 2.hours.ago, size_bytes: 5_000,
                                     object_key: "b", bucket_name: "other-bucket")
    assert_equal [ @run ], BackupRestorer.restorable(@backup)
    [ older, elsewhere ].each { |run| assert_raises(BackupRestorer::Failed) { BackupRestorer.start!(run, user: nil) } }
  end
end
