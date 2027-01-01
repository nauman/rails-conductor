require "test_helper"
require_relative "../support/signup_helpers"
require_relative "../support/fake_stripe"

class DepartureTest < ActionDispatch::IntegrationTest
  setup do
    @owner = User.create!(email: "owner@example.com")
    @org = Organization.create_for(@owner, name: "Acme")
    @org.update!(onboarded_at: Time.current, signup_source: "customer", stripe_customer_id: "cus_1")
    @other = Organization.create_for(User.create!(email: "other@example.com"), name: "Other")
    [ @org, @other ].each { |org| fill(org) }
    sign_in(@owner)
  end

  def sign_in(user)
    reset!
    session_record = Passwordless::Session.create!(authenticatable: user)
    get "/users/sign_in/#{session_record.to_param}/#{session_record.token}"
  end

  # A row in every table an organization can have rows in.
  def fill(org)
    user = org.users.first
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: org)
    server = org.servers.create!(name: "box", status: "online", ip_address: "93.184.216.#{org.id % 200}", ssh_key: key, ssh_user: "deploy", ownership_verified_at: Time.current)
    app = org.apps.create!(name: "Shop", slug: "shop-#{org.id}", server: server, deploy_method: "docker", repository_url: "https://github.com/x/y.git")
    app.env_variables.create!(key: "TOP_SECRET", value: "hunter2-#{org.id}")
    app.deployments.create!(server: server, user: user, status: "succeeded", deploy_method: "docker", commit_sha: "abc123")
    cluster = org.database_clusters.create!(name: "c", container_name: "c", server: server, admin_username: "conductor", admin_password: "pw", port: 5432)
    database = cluster.databases.create!(organization: org, app: app, name: "shop", username: "shop", password: "pw", status: "active")
    credential = org.credentials.create!(name: "s", provider: "object_storage", storage_vendor: "wasabi", region: "us-east-1", bucket_name: "acme-backups", api_key: "K", api_secret: "S3CRET")
    credential.update_columns(verified_at: Time.current)
    backup = org.backups.create!(app: app, server: server, credential: credential)
    run = backup.runs.create!(trigger: "manual", status: "completed", dispatched_at: Time.current, object_key: "shop/1.sql.gz")
    BackupRestore.create!(organization: org, app: app, backup: backup, backup_run: run, database: database, user: user, status: "completed")
    org.invitations.create!(email: "guest@example.com", invited_by: user)
    org.trust_events.create!(from_level: "new", to_level: "trusted", reason: "x", user: user)
    org.abuse_flags.create!(kind: "admin_note")
    ApiToken.generate(user: user, name: "t", organization: org)
    script = org.scripts.create!(name: "s", body: "true", script_type: "provision")
    ScriptRun.new(script: script, server: server, user: user).save!(validate: false)
    AppCommandRun.create!(organization: org, app: app, app_name: app.name, server: server, user: user, command: [ "true" ])
    { CronJob => { server: server, app: app, name: "c", command: "true", cron_expression: "0 * * * *", schedule: "hourly" },
      DatabasePull => { server: server, app: app, user: user }, McpCall => { user: user, tool_name: "x" },
      AppTransfer => { app: app, target_server: server, source_server: server }, Decommission => { app: app, server: server },
      StorageBucket => { app: app, name: "b-#{org.id}", cloudflare_account_id: "x" },
      Subscription => { stripe_id: "sub_#{org.id}", status: "canceled" } }.each do |model, attributes|
      model.new(attributes.merge(organization: org)).save!(validate: false)
    end
    Jazari::Runbook.new(runbookable_type: "App", runbookable_id: app.id, recipe_id: "x", topic: "x").save!(validate: false) unless Jazari::Runbook.exists?(runbookable_type: "App", runbookable_id: app.id)
  end

  def owned_rows(org)
    tables = ActiveRecord::Base.connection.tables.select { |table| ActiveRecord::Base.connection.column_exists?(table, :organization_id) }
    tables.index_with { |table| ActiveRecord::Base.connection.select_value("SELECT count(*) FROM #{table} WHERE organization_id = #{org.id}").to_i }
  end

  test "deleting removes every row it owns, and none of anybody else's" do
    before = owned_rows(@other)
    unfilled = owned_rows(@org).select { |_, count| count.zero? }.keys
    assert_empty unfilled - %w[oauth_access_grants oauth_access_tokens], "fill a row here, so that this test covers the table"

    delete departure_path, params: { confirm_name: "acme" }
    assert Organization.exists?(@org.id), "the name has to match"

    delete departure_path, params: { confirm_name: "Acme", account: "1" }
    refute Organization.exists?(@org.id)
    assert_equal [ 0 ], owned_rows(@org).values.uniq
    assert_equal before, owned_rows(@other)
    assert_equal 1, EnvVariable.count
    assert_equal 1, BackupRun.count
    assert_equal 1, Jazari::Runbook.count
    refute User.exists?(@owner.id)
    get dashboard_path
    assert_redirected_to user_sign_in_path
  end

  test "it waits for a backup that is being made" do
    run = @org.backups.first.runs.create!(trigger: "manual", status: "running", dispatched_at: Time.current, started_at: Time.current)
    delete departure_path, params: { confirm_name: "Acme" }
    assert_match(/backup is being made/, flash[:alert])
    assert Organization.exists?(@org.id)
    run.update!(status: "completed")
    delete departure_path, params: { confirm_name: "Acme" }
    refute Organization.exists?(@org.id)
  end

  test "every subscription that Stripe goes on charging has to be cancelled first" do
    ENV["STRIPE_SECRET_KEY"], ENV["STRIPE_WEBHOOK_SECRET"] = "sk_test_x", "whsec_x"
    FakeStripe.during do |stripe|
      stripe.set_up!
      ending, other = Array.new(2) { stripe.subscribe("cus_1", stripe.prices.first) }
      ending.merge!("cancel_at_period_end" => true)
      delete departure_path, params: { confirm_name: "Acme" }
      assert_match(/Cancel the subscription/, flash[:alert])
      assert Organization.exists?(@org.id)

      other.merge!("cancel_at" => 20.days.from_now.to_i)
      delete departure_path, params: { confirm_name: "Acme" }
      refute Organization.exists?(@org.id)
    end
  ensure
    ENV.delete("STRIPE_SECRET_KEY")
    ENV.delete("STRIPE_WEBHOOK_SECRET")
  end

  test "the export leaves out a login that is part of an address" do
    @org.apps.first.update_columns(repository_url: "https://me:ghp_t0ken@github.com/x/y.git")
    @org.cron_jobs.first.update_columns(command: "curl https://me:pa55@example.com/ping && psql postgres://u:pw9@db/x")
    get export_departure_path
    assert_no_match(/ghp_t0ken|pa55|pw9/, response.body)
    assert_includes response.body, "https://github.com/x/y.git"
    assert_includes response.body, "psql postgres://db/x"
    [ %(curl "https://api.example.com?email=a@example.org"), %(curl 'https://example.com#a@b' "https://example.com" "x@y"), "mail https://example.com/a@b" ].each do |command|
      @org.cron_jobs.first.update_columns(command: command)
      get export_departure_path
      assert_equal command, response.parsed_body["scheduled_jobs"].first["command"]
    end
    { "psql postgres://u:p@w9@db/x" => "psql postgres://db/x",
      %(curl "https://u:pa'ss@api.example/ping") => %(curl "https://api.example/ping"),
      %(curl "https://u:pa>ss@api.example/ping") => %(curl "https://api.example/ping"),
      %(curl "https://u:p@a>ss@api.example/ping") => %(curl "https://api.example/ping") }.each do |command, shown|
      @org.cron_jobs.first.update_columns(command: command)
      get export_departure_path
      assert_equal shown, response.parsed_body["scheduled_jobs"].first["command"]
    end
    @org.apps.first.update_columns(repository_url: "git@github.com:x/y.git")
    get export_departure_path
    assert_includes response.body, "git@github.com:x/y.git"
  end

  test "a customer who deletes their organization stays a customer, whoever they are to it" do
    colleague, invited, removed = %w[colleague guest removed].map { |name| User.create!(email: "#{name}@example.com") }
    [ colleague, removed ].each { |user| @org.add_member(user) }
    @org.memberships.find_by!(user: removed).destroy!
    ours = User.create!(email: "ours@example.com")
    Organization.create!(name: "Ours").add_member(ours, role: :owner)
    @org.add_member(ours)
    delete departure_path, params: { confirm_name: "Acme" }
    refute Organization.exists?(@org.id)

    [ @owner, colleague, invited, removed ].each do |user|
      fresh = User.find(user.id).ensure_personal_organization!
      assert_equal [ user.email, "customer", false ], [ user.email, fresh.signup_source, fresh.control_plane_execution_allowed? ]
    end
    assert_nil ours.reload.outside_source
    assert Organization.create_for(ours, name: "side").control_plane_execution_allowed?
  end

  test "the account goes with everything that points at it" do
    SignupIntent.start!(email: @owner.email, ip: "203.0.113.5")
    invitation = @other.invitations.create!(email: "friend@example.com", invited_by: @owner)
    @other.apps.first.deployments.update_all(user_id: @owner.id)
    delete departure_path, params: { confirm_name: "Acme", account: "1" }
    refute User.exists?(@owner.id)
    assert_empty SignupIntent.where(email_digest: SignupIntent.email_digest("owner@example.com"))
    assert_nil invitation.reload.invited_by
    assert_includes InvitationMailer.invite(invitation).text_part.body.to_s, "Somebody invited you"
    invitation.accept!(User.create!(email: "friend@example.com"))
  end

  test "it waits for a checkout that is being opened, and nothing opens for it afterwards" do
    ENV["STRIPE_SECRET_KEY"], ENV["STRIPE_WEBHOOK_SECRET"] = "sk_test_x", "whsec_x"
    wait = Billing::LOCK_WAIT
    silence_warnings { Billing.const_set(:LOCK_WAIT, 0) }
    session = PG.connect(Organization.connection.raw_connection.conninfo_hash.compact)
    session.exec("SELECT pg_advisory_lock(#{EdgeLock::BILLING_NAMESPACE}, #{@org.id})")
    FakeStripe.during do |stripe|
      stripe.set_up!
      delete departure_path, params: { confirm_name: "Acme" }
      assert_match(/try again in a minute/, flash[:alert])
      assert Organization.exists?(@org.id)
      session.close

      late = BillingCheckout.new(Organization.find(@org.id))
      delete departure_path, params: { confirm_name: "Acme" }
      refute Organization.exists?(@org.id)
      error = assert_raises(BillingCheckout::Refused) { late.subscribe(Plan.trial, "month", email: "o@example.com", success_url: "a", cancel_url: "b") }
      assert_match(/has been deleted/, error.message)
      assert_empty stripe.sessions
    end
  ensure
    session.close unless session.nil? || session.finished?
    silence_warnings { Billing.const_set(:LOCK_WAIT, wait) }
    ENV.delete("STRIPE_SECRET_KEY")
    ENV.delete("STRIPE_WEBHOOK_SECRET")
  end

  test "the account stays when it was not asked for, or belongs to another organization too" do
    @other.add_member(@owner, role: :member)
    delete departure_path, params: { confirm_name: "Acme", account: "1" }
    refute Organization.exists?(@org.id)
    assert User.exists?(@owner.id)
  end

  test "not while Stripe goes on charging, or something is running" do
    @org.subscription.update!(status: "active")
    delete departure_path, params: { confirm_name: "Acme" }
    assert_match(/Cancel the subscription/, flash[:alert])

    @org.subscription.update!(cancel_at: 1.week.from_now)
    @org.apps.first.deployments.create!(server: @org.servers.first, status: "building", deploy_method: "docker")
    delete departure_path, params: { confirm_name: "Acme" }
    assert_match(/deploy is running/, flash[:alert])
    assert Organization.exists?(@org.id)
  end

  test "nothing can be paid for it afterwards, and Stripe's word on the subscription counts" do
    ENV["STRIPE_SECRET_KEY"], ENV["STRIPE_WEBHOOK_SECRET"] = "sk_test_x", "whsec_x"
    FakeStripe.during do |stripe|
      stripe.set_up!
      ask = -> { delete departure_path, params: { confirm_name: "Acme" } }

      stripe.down = true
      ask.call
      assert_match(/could not be reached/, flash[:alert])
      stripe.down = false

      @org.update!(stripe_customer_id: nil, stripe_checkout_session_id: nil)
      @org.servers.update_all(ownership_verified_at: Time.current)
      BillingCheckout.new(@org).subscribe(Plan.trial, "month", email: "owner@example.com", success_url: "https://x.test/", cancel_url: "https://x.test/")
      @org.subscription.destroy!

      # Stripe takes the money whatever this instance is set to by then.
      ENV["STRIPE_WEBHOOK_SECRET"] = nil
      # Paid a moment ago, and the webhook has not arrived.
      price = stripe.prices.first
      paid = stripe.subscribe(@org.reload.stripe_customer_id, price)
      ask.call
      assert_match(/Cancel the subscription/, flash[:alert])
      assert_equal "expired", stripe.sessions.values.sole["status"]

      paid["status"] = "canceled"
      @org.reload.subscription.update!(status: "canceled")
      ask.call
      refute Organization.exists?(@org.id)
    end
  ensure
    ENV.delete("STRIPE_SECRET_KEY")
    ENV.delete("STRIPE_WEBHOOK_SECRET")
  end

  test "another organization's app on its server stops the whole thing" do
    @other.apps.first.update_columns(server_id: @org.servers.first.id)
    before = owned_rows(@org)
    delete departure_path, params: { confirm_name: "Acme" }
    assert_match(/nothing was deleted/, flash[:alert])
    assert_equal before, owned_rows(@org)
  end

  test "the export has the settings and no secret" do
    get export_departure_path
    assert_response :success
    data = JSON.parse(response.body)
    assert_equal [ "TOP_SECRET" ], data["apps"].sole["setting_names"]
    assert_equal "abc123", data["apps"].sole["last_deployed_commit"]
    assert_equal [ "shop/1.sql.gz" ], data["backups"].sole["files"]
    [ "hunter2", "S3CRET", "PRIVATE KEY" ].each { |secret| refute_includes response.body, secret }
  end

  test "only an owner" do
    editor = User.create!(email: "editor@example.com")
    @org.add_member(editor, role: :editor)
    sign_in(editor)
    [ -> { get departure_path }, -> { get export_departure_path }, -> { delete departure_path, params: { confirm_name: "Acme" } } ].each do |attempt|
      attempt.call
      assert_redirected_to root_path
    end
    assert Organization.exists?(@org.id)
  end
end
