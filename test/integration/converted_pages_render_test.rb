require "test_helper"

# Every page converted to the shared page_head/panel furniture, rendered once with real
# records. A view can only fail two ways here — a syntax error in the ERB, or a method the
# template invents — and both are silent until someone opens the page. A deployment detail
# page shipped broken for exactly that reason: no test ever rendered it.
class ConvertedPagesRenderTest < ActionDispatch::IntegrationTest
  # NOTE: not @app — ActionDispatch::IntegrationTest#app is the Rack application, and
  # assigning over it breaks every request in the class.
  setup do
    user = User.create!(email: "pages@example.com", admin: true)
    @org = Organization.create_for(user, name: "Pages")
    @org.update!(onboarded_at: Time.current)

    @key = @org.ssh_keys.create!(name: "fleet", private_key: valid_private_key)
    @server = @org.servers.create!(name: "box-1", ip_address: "203.0.113.10", ssh_key: @key,
                                   provider: "hetzner", region: "fsn1", status: "online",
                                   cpu_percent: 42, memory_used_mb: 2048, memory_total_mb: 8192,
                                   disk_percent: 61, metrics_updated_at: Time.current)
    @subject = @org.apps.create!(name: "Shop", slug: "shop", deploy_method: "docker", server: @server,
                             domain: "shop.example.com", status: "running", container_status: "running",
                             last_status_check_at: Time.current, repository_url: "https://github.com/acme/shop")
    @deployment = @subject.deployments.create!(status: "failed", started_at: 3.minutes.ago,
                                           completed_at: 1.minute.ago, commit_sha: "abc1234def",
                                           cause_class: "infrastructure", user: user)
    @credential = @org.credentials.create!(name: "R2", provider: "cloudflare", api_key: "k", api_secret: "s",
                                            active: true, verified_at: Time.current)
    @backup = @org.backups.create!(app: @app, server: @server, credential: @credential,
                                    provider: "cloudflare_r2", bucket_name: "pages-backups",
                                    schedule: "daily", retention_days: 14, enabled: true,
                                    status: "completed", last_run_at: 2.hours.ago)

    session = Passwordless::Session.create!(authenticatable: user)
    get "/users/sign_in/#{session.identifier}/#{session.token}"
  end

  test "a deployment page leads with the app's own deploy number and labels the id fleet-wide" do
    get deployment_path(@deployment)

    assert_response :success
    assert_includes response.body, "Shop deploy #1"
    assert_includes response.body, "fleet-wide id"

    get app_path(@subject)
    assert_includes response.body, "is fleet-wide"
  end

  test "a deployment page shows the migration outcome and each verification check" do
    @deployment.update!(status: "succeeded",
                        migration: { "status" => "succeeded", "command" => "bin/migrate", "image" => "acme/shop:abc",
                                     "exit_code" => 0, "output" => "migrated 2" },
                        verification: { "passed" => false, "checks" => [
                          { "key" => "running_sha", "status" => "pass", "detail" => "running abc" },
                          { "key" => "health", "status" => "fail", "detail" => "answered 502" } ] })

    get deployment_path(@deployment)

    assert_response :success
    assert_includes response.body, "Pre-swap migration"
    assert_includes response.body, "bin/migrate"
    assert_includes response.body, "answered 502"
    assert_includes response.body, "not verified"
  end

  test "the environment form stores a migration-only secret the app page labels but never reveals" do
    post app_env_variables_path(@subject),
         params: { env_variable: { key: "MIGRATOR_DATABASE_URL", value: "postgres://o:zz77@db/x", scope: "migration" } }

    var = @subject.migration_env_variables.find_by!(key: "MIGRATOR_DATABASE_URL")
    assert var.secret?
    assert_empty @subject.env_variables.where(key: "MIGRATOR_DATABASE_URL")

    get app_path(@subject)
    assert_includes response.body, "migration only"
    refute_includes response.body, "zz77"

    delete app_env_variable_path(@subject, var)
    refute EnvVariable.exists?(var.id)
  end

  # Audit finding: an edit that asks to move a runtime value into migration scope
  # must not quietly save the new value on the RUNTIME row, where the app gets it.
  test "an edit that changes a variable's scope is refused, leaving the value where it was" do
    var = @subject.env_variables.create!(key: "OWNER_URL", value: "old", secret: true)

    patch app_env_variable_path(@subject, var), params: { env_variable: { value: "postgres://o:new@db/x", scope: "migration" } }

    assert_equal "old", var.reload.value
    assert_equal "runtime", var.scope
  end

  test "every converted page renders" do
    paths = {
      "dashboard" => dashboard_path,
      "apps index" => apps_path,
      "app detail" => app_path(@subject),
      "servers index" => servers_path,
      "server detail" => server_path(@server),
      "backups index" => backups_path,
      "backup detail" => backup_path(@backup),
      "deployment detail" => deployment_path(@deployment),
      "credentials" => credentials_path,
      "ssh keys" => ssh_keys_path,
      "users" => users_path,
      "members" => members_path,
      "database clusters" => database_clusters_path,
      "database pulls" => database_pulls_path,
      "app logs" => logs_app_path(@subject),
      "app jobs" => jobs_app_path(@subject),
      "mcp tokens" => mcp_tokens_path,
      "integrations" => integrations_path,
      "new app" => new_app_path,
      "edit app" => edit_app_path(@subject),
      "new server" => new_server_path,
      "edit server" => edit_server_path(@server),
      "new backup" => new_backup_path,
      "edit backup" => edit_backup_path(@backup),
      "new credential" => new_credential_path,
      "edit credential" => edit_credential_path(@credential),
      "new ssh key" => new_ssh_key_path,
      "ssh key detail" => ssh_key_path(@key),
      "edit ssh key" => edit_ssh_key_path(@key),
      "scripts" => scripts_path,
      "organizations" => organizations_path,
      "admin organizations" => admin_organizations_path,
      "admin users" => admin_users_path,
      "admin mcp activity" => admin_mcp_calls_path,
      "server logs" => logs_server_path(@server)
    }

    paths.each do |name, path|
      get path
      assert_response :success, "#{name} (#{path}) did not render"
      # The shared header is the contract for a converted page: it always states a
      # situation in an h1, so a page that regressed to the old markup fails here too.
      assert_select "h1", { minimum: 1 }, "#{name} has no headline"
    end
  end

  # A form inside a form ends the outer one in the browser, and whatever follows belongs
  # to no form: "Create Backup" did nothing when clicked. The markup looks fine to every
  # test that posts directly.
  test "no page puts a form inside a form" do
    pages = [ app_path(@subject), new_app_path, edit_app_path(@subject), server_path(@server), new_server_path, edit_server_path(@server),
              backups_path, backup_path(@backup), new_backup_path, edit_backup_path(@backup), credentials_path, new_credential_path,
              edit_credential_path(@credential), ssh_keys_path, new_ssh_key_path, members_path, database_clusters_path, new_database_cluster_path,
              database_pulls_path, mcp_tokens_path, users_path, jobs_app_path(@subject) ]

    nested = pages.select do |path|
      get path
      assert_response :success, path
      depth = 0
      response.body.scan(%r{<(/?)form\b}).any? { |(closing)| (depth += closing.empty? ? 1 : -1) > 1 }
    end
    assert_empty nested
  end

  test "a new backup runs every night unless someone unticks it" do
    get new_backup_path
    assert_select "input[type=checkbox][name='backup[enabled]'][checked]"
    assert_select "input[name='backup[retention_days]'][value='14']"
  end

  test "the bucket in the backup form can be created from it" do
    asked = []
    maker = Object.new
    maker.define_singleton_method(:create!) { |name:| asked << name; Struct.new(:ok?, :message).new(true, "made") }
    R2Bucket.stub(:new, maker) do
      post create_bucket_backups_path, params: { _method: "post", backup: { bucket_name: "from-the-form" } }
    end
    assert_equal [ "from-the-form" ], asked
  end
end
