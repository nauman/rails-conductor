require "test_helper"

class StorageConnectionTest < ActionDispatch::IntegrationTest
  setup do
    @user = User.create!(email: "storage@example.com")
    @org = Organization.create_for(@user, name: "Acme")
    @org.update!(onboarded_at: Time.current)
    sign_in(@user)
  end

  def sign_in(user)
    session_record = Passwordless::Session.create!(authenticatable: user)
    get "/users/sign_in/#{session_record.to_param}/#{session_record.token}"
  end

  def tested(ok, message = "no")
    check = Object.new
    check.define_singleton_method(:call) { StorageCheck::Result.new(ok: ok, message: message) }
    StorageCheck.stub(:new, ->(_credential) { check }) { yield }
  end

  WASABI = { storage_vendor: "wasabi", name: "Backups", bucket_name: "acme-backups", region: "eu-central-1",
             api_key: "KEYID123", api_secret: "sekret456" }.freeze

  test "the three main services come first, the others are one click away" do
    get new_storage_connection_path
    assert_response :success
    assert_equal [ "Wasabi", "Cloudflare R2", "Amazon S3" ], css_select("section a.shadow-soft span.font-display").map(&:text)
    assert_select "a", text: "Backblaze B2"
  end

  test "each form asks for what its service needs and nothing else" do
    BackupVendors.s3_compatible.each do |vendor|
      get new_storage_connection_path(vendor: vendor.key)
      assert_response :success
      assert_select "[name='credential[region]']", vendor.needs?(:region) ? 1 : 0
      assert_select "[name='credential[account_id]']", vendor.needs?(:account_id) ? 1 : 0
      assert_select "[name='credential[endpoint]']", vendor.needs?(:endpoint) ? 1 : 0
    end
  end

  test "a connection that works protects an app with one click, in its own bucket" do
    app = @org.apps.create!(name: "Shop", slug: "shop")
    tested(true) { post storage_connections_path, params: { credential: WASABI } }
    assert_redirected_to backups_path
    assert @org.credentials.last.verified?

    post protect_all_backups_path
    backup = app.reload.backups.first
    assert_equal [ "wasabi", "acme-backups" ], [ backup.provider, backup.bucket_name ]
  end

  test "one that fails is kept, says why, never shows its keys, and is not used" do
    @org.apps.create!(name: "Shop", slug: "shop")
    tested(false, "There is no bucket named acme-backups here.") { post storage_connections_path, params: { credential: WASABI } }
    connection = @org.credentials.last
    assert_redirected_to edit_storage_connection_path(connection)
    follow_redirect!
    assert_match "There is no bucket named acme-backups here.", response.body
    refute_match(/KEYID123|sekret456/, response.body)

    post protect_all_backups_path
    assert_redirected_to new_storage_connection_path
    assert_equal 0, Backup.count

    tested(true) { patch storage_connection_path(connection), params: { credential: { region: "eu-central-2", api_key: "", api_secret: "" } } }
    assert connection.reload.verified?
    assert_equal "sekret456", connection.api_secret, "a blank field keeps the stored key"
  end

  test "a change to a working connection is kept only if it works too" do
    tested(true) { post storage_connections_path, params: { credential: WASABI } }
    connection = @org.credentials.last
    tested(false, "The secret key does not belong to it.") do
      patch storage_connection_path(connection), params: { credential: { region: "eu-central-2", api_secret: "other-one" } }
    end
    assert_response :unprocessable_entity
    assert_match(/Nothing was changed.*does not belong/, response.body)
    assert_no_match(/other-one/, response.body)
    assert_equal [ "eu-central-1", "sekret456", true ], [ connection.reload.region, connection.api_secret, connection.verified? ]

    tested(true) { patch storage_connection_path(connection), params: { credential: { region: "eu-central-2", api_secret: "other-one" } } }
    assert_equal [ "eu-central-2", "other-one", true ], [ connection.reload.region, connection.api_secret, connection.verified? ]

    tested(false) { patch storage_connection_path(connection), params: { credential: { name: "New name" } } }
    assert_equal "New name", connection.reload.name
  end

  test "a test says nothing about keys that somebody else saved while it ran" do
    tested(true) { post storage_connections_path, params: { credential: WASABI } }
    connection = @org.credentials.last
    meanwhile = ->(**changes) { ->(_) { Credential.find(connection.id).update!(changes); Struct.new(:call).new(StorageCheck::Result.new(ok: true, message: "")) } }

    StorageCheck.stub(:new, meanwhile.(api_secret: "theirs", verified_at: Time.current)) do
      patch storage_connection_path(connection), params: { credential: { region: "eu-central-2" } }
    end
    assert_response :unprocessable_entity
    assert_match(/Nothing was changed.*somebody else/, response.body)
    assert_equal [ "eu-central-1", "theirs" ], [ connection.reload.region, connection.api_secret ]

    # One that does not work yet is saved first and tested after that.
    connection.update!(verified_at: nil)
    StorageCheck.stub(:new, meanwhile.(api_secret: "theirs-too")) do
      patch storage_connection_path(connection), params: { credential: { region: "eu-central-2" } }
    end
    assert_match(/somebody else/i, flash[:alert])
    assert_equal [ "eu-central-2", "theirs-too", false ], [ connection.reload.region, connection.api_secret, connection.verified? ]
  end

  test "a connection that somebody else got to work is not changed without a test" do
    tested(false) { post storage_connections_path, params: { credential: WASABI } }
    connection = @org.credentials.last
    tested_by_them = false
    theirs = lambda do |*, payload|
      next if tested_by_them || !payload[:sql].match?(/FROM "credentials" WHERE .*"credentials"."id" = /)
      tested_by_them = true
      connection.update_columns(verified_at: Time.current)
    end
    tested(false) do
      ActiveSupport::Notifications.subscribed(theirs, "sql.active_record") do
        patch storage_connection_path(connection), params: { credential: { region: "eu-central-2" } }
      end
    end
    assert_match(/Nothing was changed.*somebody else/, response.body)
    assert_equal [ "eu-central-1", true ], [ connection.reload.region, connection.verified? ]
  end

  test "changing how long a backup is kept does not move it to other storage" do
    connections = %w[acme-old acme-new].map do |bucket|
      @org.credentials.create!(name: bucket, provider: "object_storage", storage_vendor: "wasabi", api_key: "AK", api_secret: "SK",
                               region: "eu-west-2", bucket_name: bucket, verified_at: Time.current)
    end
    backup = @org.backups.create!(app: @org.apps.create!(name: "Shop", slug: "shop"), credential: connections.first, schedule: "daily")
    connections.first.update!(active: false)

    get edit_backup_path(backup)
    assert_select "select[name='backup[credential_id]'] option[selected]", count: 1 do |chosen|
      assert_equal connections.first.id.to_s, chosen.first["value"]
    end
  end

  test "what would end up in a host name is checked" do
    [ { region: "evil.example.com/#" }, { region: "eu-nowhere-1" }, { bucket_name: "../other" }, { api_key: "a b" },
      { storage_vendor: "cloudflare_r2", account_id: "evil.example.com/" },
      { storage_vendor: "minio", endpoint: "ftp://x" }, { storage_vendor: "minio", endpoint: "https://user:pw@x.example.com" } ].each do |bad|
      assert_no_difference("Credential.count") { post storage_connections_path, params: { credential: WASABI.merge(bad) } }
      assert_response :unprocessable_entity, bad.inspect
    end
  end

  test "only an owner connects storage, and only in their own organization" do
    tested(true) { post storage_connections_path, params: { credential: WASABI } }
    connection = @org.credentials.last

    editor = User.create!(email: "editor@example.com")
    @org.memberships.create!(user: editor, role: "editor")
    reset!
    sign_in(editor)
    get new_storage_connection_path
    assert_redirected_to root_path

    stranger = User.create!(email: "stranger@example.com")
    Organization.create_for(stranger, name: "Other").update!(onboarded_at: Time.current)
    reset!
    sign_in(stranger)
    get edit_storage_connection_path(connection)
    assert_response :not_found
  end

  test "another organization's connection is refused, and its bucket is not shown" do
    stranger = Organization.create_for(User.create!(email: "stranger@example.com"), name: "Other")
    theirs = stranger.credentials.create!(name: "Theirs", provider: "object_storage", storage_vendor: "wasabi", api_key: "AK",
                                          api_secret: "SK", region: "eu-west-2", bucket_name: "their-secret-bucket", verified_at: Time.current)
    assert_no_difference("Backup.count") do
      post backups_path, params: { backup: { credential_id: theirs.id, provider: "wasabi", bucket_name: "mine-mine", schedule: "daily" } }
    end
    assert_response :unprocessable_entity
    assert_no_match(/their-secret-bucket/, response.body)
  end

  test "a backup takes a connection only after its test, and keeps one that failed later" do
    app = @org.apps.create!(name: "Shop", slug: "shop")
    connection = @org.credentials.create!(name: "New", provider: "object_storage", storage_vendor: "wasabi", api_key: "AK", api_secret: "SK",
                                          region: "eu-west-2", bucket_name: "acme-new")
    backup = @org.backups.new(app: app, credential: connection, schedule: "daily")
    assert_not backup.valid?
    assert_match(/has not passed its test/, backup.errors.full_messages.to_sentence)

    connection.update!(verified_at: Time.current)
    backup.save!
    connection.update!(verified_at: nil)
    assert backup.reload.update(retention_days: 30)
  end

  test "a backup made by hand picks a connection and is asked nothing more" do
    tested(true) { post storage_connections_path, params: { credential: WASABI } }
    get new_backup_path
    assert_select "select[name='backup[credential_id]'] option", text: "Backups (Wasabi, acme-backups)"
    assert_select "[name='backup[bucket_name]']", 0

    app = @org.apps.create!(name: "Shop", slug: "shop")
    post backups_path, params: { backup: { app_id: app.id, credential_id: @org.credentials.last.id, schedule: "daily", retention_days: 14 } }
    assert_equal "acme-backups", app.backups.first.bucket_name
  end
end
