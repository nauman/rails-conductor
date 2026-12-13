require "test_helper"

# One registry login per organization, shared by its kamal apps. Every app held its
# own copy of the same registry token; when it expired, every app failed at
# `docker login` at once, and the fix was the same secret set once per app. With
# one credential, a rotation is one change.
class OrganizationRegistryCredentialTest < ActiveSupport::TestCase
  setup do
    user = User.create!(email: "reg@example.com")
    @user = user
    @org = Organization.create_for(user, name: "Acme")
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "192.0.2.10")
    @app = @org.apps.create!(name: "Appone", slug: "appone", server: @server, deploy_method: "kamal")
    @app.env_variables.create!(key: "KAMAL_IMAGE_NAMESPACE", value: "acme")
  end

  def store(username: "hub-user", password: "fleet-token", server: nil)
    input = { "action" => "set_registry", "organization_id" => @org.id, "username" => username, "password" => password }
    input["registry_server"] = server if server
    ConductorAppConfigTool.new(user: @user).call(input)
  end

  test "a kamal app with no login of its own inherits the organization's, as a deploy secret" do
    assert store.success?

    env = @app.reload.deploy_env_pairs.to_h
    assert_equal "fleet-token", env["KAMAL_REGISTRY_PASSWORD"]
    assert_equal "hub-user", env["KAMAL_REGISTRY_USERNAME"]
    assert_includes @app.deploy_secret_keys, "KAMAL_REGISTRY_PASSWORD"
    assert_equal "hub-user", @app.registry_env["KAMAL_REGISTRY_USERNAME"]
    assert_equal "hub-user", KamalConfig.new(@app).send(:registry_username)
  end

  test "the stored token is encrypted at rest and never in the tool's reply" do
    result = store

    cred = @org.registry_credential_for("docker.io")
    assert_equal "fleet-token", cred.api_secret
    refute_includes Credential.connection.select_value("SELECT api_secret FROM credentials WHERE id = #{cred.id}").to_s, "fleet-token"
    refute_includes result.value.except(:_organization).to_json, "fleet-token"
  end

  test "the app's own password wins, and set_registry names the apps that still override" do
    @app.env_variables.create!(key: "KAMAL_REGISTRY_PASSWORD", value: "app-own", secret: true)
    result = store

    assert_equal "app-own", @app.reload.deploy_env_pairs.to_h["KAMAL_REGISTRY_PASSWORD"]
    assert_equal [ "Appone" ], result.value[:overridden_by]
  end

  test "a different username on the app inherits nothing: someone else's token cannot log it in" do
    @app.env_variables.create!(key: "KAMAL_REGISTRY_USERNAME", value: "someone-else")
    store

    assert_empty @app.reload.inherited_registry_pairs
  end

  test "the same username on the app inherits only the password" do
    @app.env_variables.create!(key: "KAMAL_REGISTRY_USERNAME", value: "hub-user")
    store

    assert_equal [ [ "KAMAL_REGISTRY_PASSWORD", "fleet-token" ] ], @app.reload.inherited_registry_pairs
  end

  test "Docker Hub's other names find the same credential; another registry does not" do
    store(server: "https://index.docker.io/v1/")

    assert @org.registry_credential_for("docker.io")
    assert @org.registry_credential_for("registry-1.docker.io")
    assert_nil @org.registry_credential_for("ghcr.io")

    @app.env_variables.create!(key: "KAMAL_REGISTRY_SERVER", value: "ghcr.io")
    assert_empty @app.reload.inherited_registry_pairs
  end

  test "storing again rotates the one credential rather than adding a second" do
    store(password: "old")
    store(password: "new")

    assert_equal 1, @org.credentials.for_provider(Credential::REGISTRY_PROVIDER).count
    assert_equal "new", @app.reload.deploy_env_pairs.to_h["KAMAL_REGISTRY_PASSWORD"]
  end

  test "an inactive credential is not used" do
    store
    @org.registry_credential_for("docker.io").update!(active: false)

    assert_empty @app.reload.inherited_registry_pairs
  end

  test "a grandfathered app inherits nothing: its registry is whatever its own deploy.yml names" do
    @app.update_column(:self_describing, false)
    result = store

    assert_empty @app.reload.inherited_registry_pairs
    refute @app.deploy_env_pairs.to_h.key?("KAMAL_REGISTRY_PASSWORD")
    assert_equal [ "Appone" ], result.value[:not_inheriting]
  end

  test "a grandfathered app's image lookup keeps its old registry and its own login" do
    @app.update_column(:self_describing, false)
    @app.env_variables.create!(key: "KAMAL_REGISTRY_PASSWORD", value: "own-ghcr", secret: true)
    store

    refute @app.reload.registry_env.key?("KAMAL_REGISTRY_SERVER")
    assert_equal "own-ghcr", @app.registry_env["KAMAL_REGISTRY_PASSWORD"]
  end

  test "Kamal ops (logs, details, exec) get the shared login too" do
    store

    env = KamalOps.new(@app.reload).send(:ops_env, nil, nil)

    assert_equal "fleet-token", env["KAMAL_REGISTRY_PASSWORD"]
  end

  test "only kamal apps inherit a registry login" do
    store
    docker_app = @org.apps.create!(name: "Apptwo", slug: "apptwo", server: @server, deploy_method: "docker")

    assert_empty docker_app.inherited_registry_pairs
  end

  test "the pre-swap migration container never receives the registry login" do
    store
    @app.env_variables.create!(key: "OTHER", value: "x")

    env = @app.reload.migration_env
    refute env.key?("KAMAL_REGISTRY_PASSWORD")
    refute env.key?("KAMAL_REGISTRY_USERNAME")
    assert_equal "x", env["OTHER"]
  end

  test "readiness no longer asks for a registry password the organization supplies" do
    store
    result = AppReadinessTool.new(user: @user).call("app_id" => @app.id)

    refute_includes result.value[:missing].map { |m| m[:key] }, "KAMAL_REGISTRY_PASSWORD"
  end

  test "a blank password or username is refused" do
    refute store(password: "").success?
    refute store(username: " ").success?
    assert_nil @org.registry_credential_for("docker.io")
  end

  test "an image lookup with the inherited login asks Docker Hub, never another registry" do
    store
    @app.update!(image_name: "appone") if @app.respond_to?(:image_name=)
    hosts = []
    http = Object.new
    http.define_singleton_method(:start) do |host, _port, **, &blk|
      hosts << host
      session = Object.new
      session.define_singleton_method(:request) { |_req| Net::HTTPNotFound.new("1.1", "404", "Not Found").tap { |r| r.define_singleton_method(:body) { "{}" } } }
      blk.call(session)
    end

    RegistryImage.new(@app.reload, http: http).check("abc123")

    assert_equal "docker.io", @app.registry_env["KAMAL_REGISTRY_SERVER"]
    refute_empty hosts
    assert(hosts.all? { |h| h.end_with?("docker.io") }, "credential sent to #{hosts.inspect}")
  end

  test "a blank per-app value does not shadow the organization's login in the Kamal process env" do
    store
    @app.env_variables.create!(key: "KAMAL_REGISTRY_PASSWORD", value: "", secret: true)
    deployment = @app.deployments.create!(user: @user)

    env = KamalDeployer.new(@app.reload, deployment).send(:deploy_env)

    assert_equal "fleet-token", env["KAMAL_REGISTRY_PASSWORD"]
    assert_equal "hub-user", env["KAMAL_REGISTRY_USERNAME"]
  end

  test "storing the registry login is owner-only" do
    assert_equal :credentials, ToolAuthorization::OWNER_ONLY_ACTIONS.dig("conductor_app_config", "set_registry")
  end

  # Adopting: Conductor copies an app's stored login into the org credential, so
  # no person has to hold the token to make it org-wide.
  def give_source_login(app = @app, username: "hub-user", password: "kept-token")
    app.env_variables.create!(key: "KAMAL_REGISTRY_USERNAME", value: username)
    app.env_variables.create!(key: "KAMAL_REGISTRY_PASSWORD", value: password, secret: true)
  end

  def adopt(ref, **extra)
    ConductorAppConfigTool.new(user: @user).call({ "action" => "set_registry", "adopt_from_app" => ref }.merge(extra.stringify_keys))
  end

  test "adopt_from_app copies the app's stored login into the organization's credential" do
    give_source_login
    other = @org.apps.create!(name: "Apptwo", slug: "apptwo", server: @server, deploy_method: "kamal")

    result = adopt("Appone")

    assert result.success?, result.error
    cred = @org.registry_credential_for("docker.io")
    assert_equal "kept-token", cred.api_secret
    assert_equal "hub-user", cred.api_key
    assert_equal "Appone", result.value[:adopted_from]
    assert_equal [ "Appone" ], result.value[:overridden_by]
    assert_equal "kept-token", other.reload.deploy_env_pairs.to_h["KAMAL_REGISTRY_PASSWORD"]
  end

  test "adopt_from_app takes an app id too" do
    give_source_login
    assert adopt(@app.id.to_s).success?
    assert_equal "kept-token", @org.registry_credential_for("docker.io").api_secret
  end

  test "the adopted secret is in neither the reply nor the McpCall audit record" do
    give_source_login(password: "kept-token-zz9")
    input = { "action" => "set_registry", "adopt_from_app" => "Appone", "organization_id" => @org.id }
    result = ConductorAppConfigTool.new(user: @user).call(input)
    assert result.success?, result.error

    refute_includes result.value.except(:_organization).to_json, "kept-token-zz9"
    call = McpCall.record(tool_name: "conductor_app_config", arguments: input, result: result,
                          duration_ms: 1, user: @user, organization: @org)
    refute_includes call.reload.attributes.to_json, "kept-token-zz9"
  end

  test "a source app with no registry password of its own is refused and stores nothing" do
    result = adopt("Appone")

    refute result.success?
    assert_match(/no KAMAL_REGISTRY_PASSWORD/, result.error)
    assert_nil @org.registry_credential_for("docker.io")
  end

  test "a source app that does not exist is refused" do
    result = adopt("Nope")

    refute result.success?
    assert_nil @org.registry_credential_for("docker.io")
  end

  test "another organization's app cannot be adopted, even by an admin naming this org" do
    stranger = User.create!(email: "other@example.com")
    other_org = Organization.create_for(stranger, name: "Elsewhere")
    other_server = other_org.servers.create!(name: "elsewhere", status: "online", ip_address: "192.0.2.20")
    foreign = other_org.apps.create!(name: "Foreign", slug: "foreign", server: other_server, deploy_method: "kamal")
    give_source_login(foreign, password: "foreign-token")

    refute adopt("Foreign").success?, "a member of Acme only must not reach Elsewhere's app"

    @user.update!(admin: true)
    result = adopt("Foreign", organization_id: @org.id)
    refute result.success?
    assert_match(/not in organization/, result.error)
    assert_nil @org.registry_credential_for("docker.io")
  end

  test "adopt_from_app with a password as well is refused" do
    give_source_login
    refute adopt("Appone", password: "typed").success?
  end

  test "a username that differs from the source app's login is refused" do
    give_source_login
    result = adopt("Appone", username: "someone-else")
    refute result.success?
    assert_nil @org.registry_credential_for("docker.io")
  end

  test "a grandfathered source with no registry named is refused: its registry is in its repo" do
    give_source_login
    @app.update_column(:self_describing, false)

    result = adopt("Appone")
    refute result.success?
    assert_match(/pass registry_server/, result.error)
    assert_nil @org.registry_credential_for("docker.io")

    refute adopt("Appone", registry_server: "").success?, "a blank registry is not a registry"
    refute adopt("Appone", registry_server: "  ").success?
    assert_nil @org.credentials.find_by(provider: Credential::REGISTRY_PROVIDER)

    assert adopt("Appone", registry_server: "ghcr.io").success?
    assert_equal "kept-token", @org.registry_credential_for("ghcr.io").api_secret
    assert_nil @org.registry_credential_for("docker.io")
  end

  test "a source whose registry is known cannot be stored under another registry" do
    give_source_login
    result = adopt("Appone", registry_server: "ghcr.io")
    refute result.success?
    assert_nil @org.registry_credential_for("ghcr.io")
  end

  test "an admin naming the organization finds its app even when another org has the same name" do
    give_source_login
    @user.update!(admin: true)
    stranger = User.create!(email: "twin@example.com")
    other_org = Organization.create_for(stranger, name: "Twin")
    other_server = other_org.servers.create!(name: "twin", status: "online", ip_address: "192.0.2.30")
    other_org.apps.create!(name: "Appone", slug: "appone-twin", server: other_server, deploy_method: "kamal")

    result = adopt("Appone", organization_id: @org.id)
    assert result.success?, result.error
    assert_equal "kept-token", @org.registry_credential_for("docker.io").api_secret

    refute adopt("Appone").success?, "an ambiguous name with no organization must not pick one"
  end

  # apply_to_app: a grandfathered app cannot inherit (its registry is in its repo), so
  # Conductor copies the organization's stored login into the app's own variable.
  def grandfathered(name = "Legacy", slug = "legacy")
    @org.apps.create!(name: name, slug: slug, server: @server, deploy_method: "kamal").tap do |app|
      app.update_column(:self_describing, false)
    end
  end

  def apply(ref, **extra)
    ConductorAppConfigTool.new(user: @user).call({ "action" => "set_registry", "apply_to_app" => ref }.merge(extra.stringify_keys))
  end

  test "apply_to_app writes the organization's login into a grandfathered app's own password, as a secret" do
    store(password: "org-token-q7")
    legacy = grandfathered
    legacy.env_variables.create!(key: "KAMAL_REGISTRY_USERNAME", value: "hub-user")
    legacy.env_variables.create!(key: "KAMAL_REGISTRY_PASSWORD", value: "expired", secret: true)

    result = apply("Legacy", registry_server: "docker.io")

    assert result.success?, result.error
    var = legacy.reload.env_variables.find_by(key: "KAMAL_REGISTRY_PASSWORD")
    assert_equal "org-token-q7", var.value
    assert var.secret
    assert_equal "Legacy", result.value[:applied_to]
    assert_equal "org-token-q7", legacy.deploy_env_pairs.to_h["KAMAL_REGISTRY_PASSWORD"]
  end

  test "the applied secret is in neither the reply nor the McpCall audit record" do
    store(password: "org-token-q7")
    grandfathered
    input = { "action" => "set_registry", "apply_to_app" => "Legacy", "registry_server" => "docker.io" }
    result = ConductorAppConfigTool.new(user: @user).call(input)
    assert result.success?, result.error

    refute_includes result.value.except(:_organization).to_json, "org-token-q7"
    call = McpCall.record(tool_name: "conductor_app_config", arguments: input, result: result,
                          duration_ms: 1, user: @user, organization: @org)
    refute_includes call.reload.attributes.to_json, "org-token-q7"
  end

  test "a grandfathered app with no registry named is refused: its registry is in its repo" do
    store
    legacy = grandfathered

    result = apply("Legacy")
    refute result.success?
    assert_match(/pass registry_server/, result.error)
    refute legacy.reload.env_variables.exists?(key: "KAMAL_REGISTRY_PASSWORD")

    refute apply("Legacy", registry_server: "").success?
  end

  test "an app that sets KAMAL_REGISTRY_SERVER needs no registry_server, and a conflicting one is refused" do
    store
    legacy = grandfathered
    legacy.env_variables.create!(key: "KAMAL_REGISTRY_SERVER", value: "docker.io")

    refute apply("Legacy", registry_server: "ghcr.io").success?
    assert apply("Legacy").success?
  end

  test "no stored login for the app's registry is refused" do
    store
    legacy = grandfathered

    result = apply("Legacy", registry_server: "ghcr.io")
    refute result.success?
    assert_match(/no complete stored registry login .username and password. for ghcr.io/, result.error)
    refute legacy.reload.env_variables.exists?(key: "KAMAL_REGISTRY_PASSWORD")
  end

  test "an app that logs in as a different user is refused: the token would not log it in" do
    store
    legacy = grandfathered
    legacy.env_variables.create!(key: "KAMAL_REGISTRY_USERNAME", value: "someone-else")

    refute apply("Legacy", registry_server: "docker.io").success?
    refute legacy.reload.env_variables.exists?(key: "KAMAL_REGISTRY_PASSWORD")
  end

  test "a self-describing app is refused: it inherits already" do
    store
    result = apply("Appone")
    refute result.success?
    assert_match(/inherits/, result.error)
    refute @app.reload.env_variables.exists?(key: "KAMAL_REGISTRY_PASSWORD")
  end

  test "another organization's app cannot receive this organization's login" do
    store
    stranger = User.create!(email: "far@example.com")
    other_org = Organization.create_for(stranger, name: "Faraway")
    other_server = other_org.servers.create!(name: "far", status: "online", ip_address: "192.0.2.40")
    foreign = other_org.apps.create!(name: "Foreign", slug: "foreign-far", server: other_server, deploy_method: "kamal")
    foreign.update_column(:self_describing, false)

    refute apply("Foreign", registry_server: "docker.io").success?

    @user.update!(admin: true)
    result = apply("Foreign", registry_server: "docker.io", organization_id: @org.id)
    refute result.success?
    assert_match(/not in organization/, result.error)
    refute foreign.reload.env_variables.exists?(key: "KAMAL_REGISTRY_PASSWORD")
  end

  test "apply_to_app refuses a username, a password, or adopt_from_app alongside it" do
    store
    grandfathered
    refute apply("Legacy", registry_server: "docker.io", password: "typed").success?
    refute apply("Legacy", registry_server: "docker.io", username: "hub-user").success?
    refute apply("Legacy", registry_server: "docker.io", adopt_from_app: "Appone").success?
  end

  test "an app with no registry username gets the organization's username with the password" do
    store
    legacy = grandfathered

    assert apply("Legacy", registry_server: "docker.io").success?
    env = legacy.reload.env_hash
    assert_equal "hub-user", env["KAMAL_REGISTRY_USERNAME"]
    assert_equal "fleet-token", env["KAMAL_REGISTRY_PASSWORD"]
  end

  test "apply_to_app records the registry host, so a later image lookup sends the login only there" do
    store
    legacy = grandfathered
    assert apply("Legacy", registry_server: "docker.io").success?

    assert_equal "docker.io", legacy.reload.env_hash["KAMAL_REGISTRY_SERVER"]
    assert_equal "docker.io", Credential.registry_host(legacy.registry_env["KAMAL_REGISTRY_SERVER"])
  end

  test "a stored login with no username is refused rather than installed half" do
    store
    @org.registry_credential_for("docker.io").update_column(:api_key, "")
    legacy = grandfathered

    refute apply("Legacy", registry_server: "docker.io").success?
    refute legacy.reload.env_variables.exists?(key: "KAMAL_REGISTRY_PASSWORD")
  end
end
