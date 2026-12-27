require "test_helper"

# "We take backups" is not a guarantee. "We restored last night's dump into a
# clean postgres and it came back with 187 tables" is.
#
# Before this, every backup in the fleet read `never_tested` — ten green
# schedules and zero evidence any of them could be restored. The 0-byte guard
# catches an empty dump; nothing caught a dump that uploads fine and will not
# restore.
class BackupRestoreVerifierTest < ActiveSupport::TestCase
  class FakeSsh
    attr_reader :commands

    # responses: substring => output (or :fail to make that command fail)
    def initialize(responses = {})
      @responses = responses
      @commands = []
    end

    def execute_with_status(cmd, input: nil)
      @inputs = [ *@inputs, input ].compact
      @commands << cmd
      key = @responses.keys.select { |k| cmd.include?(k.to_s) }.max_by { |k| k.to_s.length }
      value = key ? @responses[key] : ""
      return { success: false, output: "", stderr: "boom" } if value == :fail

      { success: true, output: value, stderr: "" }
    end
  end

  setup do
    user = User.create!(email: "verify@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.1")
    @cred = @org.credentials.create!(name: "r2", provider: "cloudflare",
                                     api_key: "AK", api_secret: "SK", account_id: "acct1")
    @app = @org.apps.create!(name: "InventList", slug: "inventlist", server: @server,
                             deploy_method: "docker", port: 3000,
                             repository_url: "https://github.com/x/y.git")
    @backup = @org.backups.create!(provider: "cloudflare_r2", bucket_name: "mybucket",
                                   credential: @cred, server: @server, app: @app,
                                   schedule: "daily", enabled: true)
    @run = @backup.record_dispatch!(trigger: "scheduled")
    @run.start!
    @run.complete!(size_bytes: 5_000_000, object_key: "mybucket_20260803_030000.sql.gz")
  end

  # A restore that reports success while producing an empty database is the same
  # trap as a 0-byte dump reporting success.
  def healthy_responses
    {
      "aws s3 cp"     => "download: s3://mybucket/... to /tmp/...",
      "gzip -t"       => "",
      "pg_isready"    => "accepting connections",
      "gunzip"        => "",
      # Match on fragments that survive Shellwords.escape — the SQL reaches the
      # shell as `select\ count\(\*\)\ from\ information_schema.tables`.
      "pg_database"   => "inventlist_production",
      "information_schema.tables" => "187",
      "n_live_tup"    => "42000"
    }
  end

  def verify(responses)
    ssh = FakeSsh.new(responses)
    [ BackupRestoreVerifier.new(@backup, ssh: ssh).verify!, ssh ]
  end

  test "a restorable dump is recorded as verified with what was actually found" do
    result, = verify(healthy_responses)

    assert_equal "verified", result.status
    assert_equal 187, result.tables
    @backup.reload
    assert_equal "verified", @backup.verification_status
    assert @backup.verified_at.present?
    assert_match "187", @backup.verification_note
  end

  # THE point. A dump that restores into zero tables is not a backup.
  test "a restore producing no tables is a FAILURE, not a pass" do
    result, = verify(healthy_responses.merge("information_schema.tables" => "0"))

    assert_equal "failed", result.status
    assert_match(/no tables/i, result.detail)
    assert_equal "failed", @backup.reload.verification_status
  end

  test "a download that fails is recorded as failed, never as verified" do
    result, = verify(healthy_responses.merge("aws s3 cp" => :fail))

    assert_equal "failed", result.status
    assert_match(/download/i, result.detail)
    assert_equal "failed", @backup.reload.verification_status
  end

  test "a restore command that errors is recorded as failed" do
    result, = verify(healthy_responses.merge("gunzip" => :fail))

    assert_equal "failed", result.status
    assert_equal "failed", @backup.reload.verification_status
  end

  # Safety. The whole feature is worthless — worse than worthless — if verifying
  # a backup can touch the live database.
  test "the restore happens in a THROWAWAY container, never against the live cluster" do
    _, ssh = verify(healthy_responses)
    joined = ssh.commands.join("\n")

    assert_match(/docker run -d --name conductor-verify-/, joined,
                 "must spin up its own postgres")

    # The real DB container may be READ, to match the postgres version (a pg18
    # dump will not restore into pg16). What must never happen is a write path
    # into it: every psql/restore command must target the throwaway container.
    writes = joined.lines.select { |l| l.match?(/psql|gunzip|pg_isready/) }
    assert writes.any?, "sanity: there should be restore commands to inspect"
    writes.each do |line|
      assert_match(/conductor-verify-/, line, "restore command must target the throwaway: #{line}")
      assert_no_match(/inventlist-db/, line, "must never restore into the live database: #{line}")
    end

    assert_no_match(/dropdb|DROP DATABASE/i, joined,
                    "verification never drops anything that isn't its own container")
  end

  test "the throwaway container and downloaded dump are always cleaned up" do
    _, ssh = verify(healthy_responses)
    joined = ssh.commands.join("\n")

    assert_match(/docker rm -f conductor-verify-/, joined)
    assert_match(%r{rm -f /tmp/conductor-verify-}, joined)
  end

  test "cleanup still runs when the restore fails" do
    _, ssh = verify(healthy_responses.merge("gunzip" => :fail))

    assert_match(/docker rm -f conductor-verify-/, ssh.commands.join("\n"),
                 "a failed verification must not leak a container onto the box")
  end

  test "credentials are passed as env, and the vendor endpoint is used" do
    _, ssh = verify(healthy_responses)
    cp = ssh.commands.find { |c| c.include?("aws s3 cp") }

    assert_no_match(/AK/, cp)
    assert_match(/\AAK\n/, ssh.instance_variable_get(:@inputs).sole)
    assert_match "s3://mybucket/mybucket_20260803_030000.sql.gz", cp
    assert_match "acct1.r2.cloudflarestorage.com", cp
  end

  test "a backup with no verifiable run is skipped rather than guessed at" do
    BackupRun.update_all(object_key: nil)

    result, ssh = verify(healthy_responses)

    assert_equal "skipped", result.status
    assert_empty ssh.commands, "must not touch the box when there is nothing to verify"
    assert_equal "never_tested", @backup.reload.verification_status,
                 "skipping is not a failure — nothing was tested"
  end

  # --- codex review fixes -------------------------------------------------

  # HIGH #2: the restore ended in `|| true`, discarding the one signal that
  # matters — gunzip failing on a TRUNCATED archive. A half-downloaded dump
  # could restore a schema with no data and still be recorded `verified`.
  test "the restore pipeline runs under pipefail and its status is not discarded" do
    _, ssh = verify(healthy_responses)
    restore = ssh.commands.find { |c| c.include?("gunzip") }

    assert_match(/bash -o pipefail -c/, restore)
    assert_no_match(/\|\| true/, restore, "the restore's exit status must not be thrown away")
  end

  test "a truncated archive fails before any container is started" do
    result, ssh = verify(healthy_responses.merge("gzip -t" => :fail))

    assert_equal "failed", result.status
    assert_match(/truncated or corrupt/i, result.detail)
    assert ssh.commands.none? { |c| c.include?("docker run -d") },
           "no point starting a postgres for an archive we already know is broken"
  end

  test "a restore that fails is not recorded as verified" do
    result, = verify(healthy_responses.merge("gunzip" => :fail))

    assert_equal "failed", result.status
    assert_equal "failed", @backup.reload.verification_status
  end

  # HIGH #4: the container name was derived from the run id alone, so two
  # verifiers collided — and teardown ran `docker rm -f` even when this
  # invocation never created the container.
  test "the container name is unique per invocation, not just per run" do
    _, a = verify(healthy_responses)
    _, b = verify(healthy_responses)

    name_of = ->(ssh) { ssh.commands.join("\n")[/conductor-verify-\d+-[0-9a-f]+/] }

    assert name_of.(a), "expected a unique suffix"
    assert_not_equal name_of.(a), name_of.(b),
                     "two verifications must never share a container name"
  end

  test "a container this run never started is NOT removed" do
    _, ssh = verify(healthy_responses.merge("docker run -d" => :fail))

    assert ssh.commands.none? { |c| c.include?("docker rm -f") },
           "removing by name a container we did not create would destroy someone else's"
  end

  test "the downloaded dump is still removed when the container never started" do
    _, ssh = verify(healthy_responses.merge("docker run -d" => :fail))

    assert ssh.commands.any? { |c| c.include?("rm -f") },
           "the dump is ours by construction and must never be left behind"
  end

  # An app's own Postgres holds its cache and queue too. Those coming back proves
  # nothing about the data people would miss.
  def give_the_app_its_own_postgres(companions: Database::RAILS_COMPANIONS, made: 1.day.ago)
    cluster = @org.database_clusters.create!(name: "own", kind: "dedicated", container_name: @app.dedicated_db_container_name,
                                             server: @server, admin_username: "conductor", admin_password: "x", port: 5432)
    cluster.databases.create!(organization: @org, app: @app, name: "shop_production", username: "shop",
                              password: "x", status: "active", companions: companions, created_at: made)
  end

  test "it counts the app's main database, not one beside it" do
    give_the_app_its_own_postgres
    result, ssh = verify(healthy_responses.merge("pg_database" => "shop_production_cache\nshop_production"))

    assert_equal "verified", result.status
    assert ssh.commands.grep(/information_schema/).all? { |cmd| cmd.include?("-d shop_production ") }
  end

  test "a dump without the main database fails, whatever else came back" do
    [ Database::RAILS_COMPANIONS, [] ].each do |companions|
      @org.database_clusters.destroy_all
      give_the_app_its_own_postgres(companions: companions)
      result, = verify(healthy_responses.merge("pg_database" => "something_else", "psql -U postgres -d shop_production -tAc" => :fail))

      assert_equal "failed", result.status
    end
  end

  test "a dump from before the app got this database is judged by what it holds" do
    give_the_app_its_own_postgres(made: 1.minute.from_now)
    result, ssh = verify(healthy_responses.merge("pg_database" => "earlier"))

    assert_equal "verified", result.status
    assert ssh.commands.grep(/information_schema/).all? { |cmd| cmd.include?("-d earlier ") }
  end

  test "a dump from before that with only the cache in it is no backup" do
    [ [ "shop_production_cache", Database::RAILS_COMPANIONS ], [ "shop_production_cache", [] ],
      [ "oldshop_production_queue", Database::RAILS_COMPANIONS ] ].each do |held, companions|
      @org.database_clusters.destroy_all
      give_the_app_its_own_postgres(made: 1.minute.from_now, companions: companions)
      result, = verify(healthy_responses.merge("pg_database" => held, of_an_app => "0"))

      assert_equal "failed", result.status, held
    end
  end

  # What the count that leaves out a cache's or queue's own tables is known by.
  def of_an_app = Shellwords.escape(BackupRestoreVerifier::NO_DATA)

  # An app about work may well call its database that.
  test "a dump from before that whose only database is called like a queue counts what is in it" do
    give_the_app_its_own_postgres(made: 1.minute.from_now)
    result, ssh = verify(healthy_responses.merge("pg_database" => "work_queue", of_an_app => "12"))
    assert_equal [ "verified", 12 ], [ result.status, result.tables ]
    assert ssh.commands.grep(/information_schema/).all? { |cmd| cmd.include?("-d work_queue ") }

    result, ssh = verify(healthy_responses.merge("pg_database" => "work_queue\nwork"))
    assert_equal "verified", result.status
    assert ssh.commands.grep(/information_schema/).all? { |cmd| cmd.include?("-d work ") && cmd.exclude?("solid_") }
  end

  test "a dump of a Postgres that Conductor did not make for the app is counted by what came back" do
    give_the_app_its_own_postgres
    @app.env_variables.create!(key: "DATABASE_URL", value: "postgres://elsewhere/main", secret: true)
    result, ssh = verify(healthy_responses.merge("pg_database" => "elsewhere"))

    assert_equal "verified", result.status
    assert ssh.commands.grep(/information_schema/).all? { |cmd| cmd.include?("-d elsewhere ") }
  end
end
