require "test_helper"

class AppDatabaseProvisioningTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  def sign_in_as(user)
    user.organizations.update_all(onboarded_at: Time.current)
    ps = Passwordless::Session.create!(authenticatable: user)
    get "/users/sign_in/#{ps.identifier}/#{ps.token}"
  end

  setup do
    @user = User.create!(email: "owner@example.com")
    @org = Organization.create_for(@user, name: "Acme")
    @server = @org.servers.create!(name: "s1", status: "offline")
    @cluster = @org.database_clusters.create!(
      server: @server, name: "shared", container_name: "conductor-postgres",
      admin_username: "conductor", admin_password: "adminpw"
    )
    @target_app = @org.apps.create!(name: "Appone", server: @server, status: "stopped", deploy_method: "docker")
    sign_in_as(@user)
  end

  test "provisioning a database for an app links it with a sane name" do
    fake = Object.new
    def fake.create_database(**) = { "action" => "created" }

    assert_difference -> { @target_app.databases.count }, 1 do
      PostgresClusterClient.stub(:new, fake) do
        post provision_database_app_path(@target_app)
      end
    end

    db = @target_app.databases.last
    assert_equal "appone_production", db.name
    assert_equal "appone", db.username
    assert_equal @target_app, db.app
    assert_equal @cluster, db.database_cluster
  end

  test "provisioning without a cluster is a friendly error" do
    @cluster.destroy
    assert_no_difference -> { Database.count } do
      post provision_database_app_path(@target_app)
    end
    assert_redirected_to @target_app
  end

  test "the app gets the URLs of a database on a shared cluster, and a value it had stays" do
    fake = Object.new
    def fake.create_database(**) = { "action" => "created" }
    PostgresClusterClient.stub(:new, fake) { post provision_database_app_path(@target_app) }

    assert_equal %w[CABLE_DATABASE_URL CACHE_DATABASE_URL DATABASE_URL QUEUE_DATABASE_URL], @target_app.env_variables.pluck(:key).sort
    assert_equal 4, @target_app.env_variables.secrets.count

    # Decided at each deploy, by what the app is then.
    jobs = -> { App.find(@target_app.id).deploy_env_pairs.to_h["SOLID_QUEUE_IN_PUMA"] }
    @target_app.update!(deploy_method: "docker")
    assert_equal "true", jobs.call
    mine = @target_app.env_variables.create!(key: "SOLID_QUEUE_IN_PUMA", value: "false")
    assert_nil jobs.call, "Puma takes any value for a yes"
    mine.destroy!
    queue = @target_app.env_variables.find_by!(key: "QUEUE_DATABASE_URL")
    [ "postgres://elsewhere/jobs", "postgres://me:secret@elsewhere/#{queue.value.split("/").last}" ].each do |somewhere_else|
      queue.update!(value: somewhere_else)
      assert_nil jobs.call
    end

    kept = @org.apps.create!(name: "Kept", server: @server, deploy_method: "docker")
    kept.env_variables.create!(key: "DATABASE_URL", value: "postgres://elsewhere/db")
    PostgresClusterClient.stub(:new, fake) { post provision_database_app_path(kept) }
    assert_equal [ "postgres://elsewhere/db" ], kept.env_variables.pluck(:value).presence || kept.env_variables.map(&:value)
  end

  test "with no cluster, the app gets a Postgres of its own and the page follows it" do
    @cluster.destroy
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server.update!(ip_address: "10.0.0.9", ssh_key: key, ssh_user: "deploy", edge_type: "kamal_proxy")

    assert_enqueued_with(job: AppPostgresJob) { post provision_database_app_path(@target_app) }
    follow_redirect!
    assert_select "#database_app_#{@target_app.id}", /setting up.*Starting Postgres on s1/m

    @target_app.databases.sole.record_setup(status: "error", detail: "no space left on device")
    get app_path(@target_app)
    assert_select "#database_app_#{@target_app.id}", /no space left on device/
    assert_select "#database_app_#{@target_app.id} button", "Try again"

    @target_app.databases.sole.record_setup(status: "active")
    get app_path(@target_app)
    assert_select "#database_app_#{@target_app.id}", /The next deploy gives the app DATABASE_URL, CACHE_DATABASE_URL/
  end

  test "a restore test is one click, once there is a dump" do
    credential = @org.credentials.create!(name: "store", provider: "aws", api_key: "k", api_secret: "s")
    backup = @org.backups.create!(provider: "aws_s3", bucket_name: "dumps", credential: credential, server: @server, app: @target_app)

    assert_no_enqueued_jobs(only: VerifyBackupRestoreJob) { post verify_backup_path(backup) }
    assert_match(/Run it first/, flash[:alert])

    backup.record_dispatch!(trigger: "manual").complete!(size_bytes: 900, object_key: "a/a.sql.gz")
    assert_enqueued_with(job: VerifyBackupRestoreJob, args: [ backup.id, { requested: true } ]) { post verify_backup_path(backup) }

    backup.begin_run!
    backup.mark_completed!(size_bytes: 900)
    backup.record_restore_success!(note: "restored a.sql.gz into a clean postgres: 12 tables")
    get backup_path(backup)
    assert_select "body", /12 tables/
  end
end
