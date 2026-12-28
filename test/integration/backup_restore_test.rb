require "test_helper"

class BackupRestoreTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @owner = User.create!(email: "owner@example.com")
    @org = Organization.create_for(@owner, name: "Acme")
    @org.update!(onboarded_at: Time.current)
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.1", ssh_key: key, ssh_user: "deploy")
    @shop = @org.apps.create!(name: "Shop", slug: "shop", server: server, deploy_method: "docker", database_mode: "dedicated",
                             repository_url: "https://github.com/x/y.git")
    cluster = @org.database_clusters.create!(name: "c", container_name: @shop.dedicated_db_container_name, server: server, kind: "dedicated",
                                             admin_username: "conductor", admin_password: "pw", port: 5432)
    @db = cluster.databases.create!(organization: @org, app: @shop, name: "shop_production", username: "shop", password: "pw",
                                    status: "active", created_at: 2.days.ago)
    credential = @org.credentials.create!(name: "s", provider: "object_storage", storage_vendor: "wasabi", region: "us-east-1",
                                          bucket_name: "acme-backups", api_key: "K", api_secret: "S", verified_at: Time.current)
    @backup = @org.backups.create!(app: @shop, server: server, credential: credential, enabled: true, retention_days: 14)
    @run = @backup.runs.create!(trigger: "manual", status: "completed", dispatched_at: 1.day.ago, size_bytes: 5_000, object_key: "a")
    sign_in(@owner)
  end

  def sign_in(user)
    reset!
    session_record = Passwordless::Session.create!(authenticatable: user)
    get "/users/sign_in/#{session_record.to_param}/#{session_record.token}"
  end

  test "an owner restores a dump after typing the app's name" do
    get backup_path(@backup)
    assert_select "a[href='#{new_backup_restore_path(@backup, run_id: @run.id)}']", text: "Restore"
    get new_backup_restore_path(@backup, run_id: @run.id)
    assert_response :success

    assert_no_difference("BackupRestore.count") { post backup_restores_path(@backup), params: { run_id: @run.id, confirm_name: "shop?" } }
    assert_response :unprocessable_entity

    assert_enqueued_with(job: BackupRestoreJob) { post backup_restores_path(@backup), params: { run_id: @run.id, confirm_name: "Shop" } }
    follow_redirect!
    assert_select "[data-restore-status=queued]", 1
  end

  test "the kept copy is offered back, and another organization cannot reach it" do
    restore = BackupRestore.create!(organization: @org, app: @shop, backup: @backup, backup_run: @run, database: @db, user: @owner,
                                    status: "completed", previous_database: "shop_production_before_1", detail: "4 tables restored.")
    get backup_path(@backup)
    assert_select "form[action='#{switch_backup_restore_path(@backup, restore)}']", 1

    stranger = User.create!(email: "stranger@example.com")
    Organization.create_for(stranger, name: "Other").update!(onboarded_at: Time.current)
    sign_in(stranger)
    [ -> { post switch_backup_restore_path(@backup, restore) }, -> { delete copy_backup_restore_path(@backup, restore) },
      -> { post backup_restores_path(@backup), params: { run_id: @run.id, confirm_name: "Shop" } } ].each do |attempt|
      attempt.call
      assert_response :not_found
    end
  end

  test "an editor sees the dumps and cannot restore one" do
    editor = User.create!(email: "editor@example.com")
    @org.memberships.create!(user: editor, role: "editor")
    sign_in(editor)
    get backup_path(@backup)
    assert_response :success
    assert_select "a", text: "Restore", count: 0
    assert_no_difference("BackupRestore.count") { post backup_restores_path(@backup), params: { run_id: @run.id, confirm_name: "Shop" } }
  end

  test "an app whose database is somewhere else is told so" do
    @shop.env_variables.create!(key: "DATABASE_URL", value: "postgres://elsewhere/x")
    get backup_path(@backup)
    assert_match "does not use a database Conductor made for it", CGI.unescapeHTML(response.body)
    get new_backup_restore_path(@backup, run_id: @run.id)
    assert_redirected_to backup_path(@backup)
  end

  test "an app with restores can still be deleted, and a scheduled backup waits for a running one" do
    restore = BackupRestore.create!(organization: @org, app: @shop, backup: @backup, backup_run: @run, database: @db, status: "running", step: "x")
    @backup.update_columns(next_run_at: 1.minute.ago)
    RunScheduledBackupsJob.perform_now
    assert_equal 1, @backup.runs.count
    restore.update!(status: "completed")
    RunScheduledBackupsJob.perform_now
    assert_equal 2, @backup.runs.count

    assert @shop.destroy
    assert @owner.reload
    refute BackupRestore.exists?(restore.id)
  end
end
