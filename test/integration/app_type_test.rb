require "test_helper"

# What the form and an agent offer: the type, and only what the organization can use.
class AppTypeRequestTest < ActionDispatch::IntegrationTest
  def sign_in(user)
    ps = Passwordless::Session.create!(authenticatable: user)
    get "/users/sign_in/#{ps.identifier}/#{ps.token}"
  end

  setup do
    @operator = User.create!(email: "team@example.com")
    @team = Organization.create_for(@operator, name: "Team")
    @team.update!(onboarded_at: Time.current)
    @customer, @outside = signed_up_tenant(trust_level: "trusted")
  end

  test "a customer's form has the app types, and no Kamal, control build or Conductor itself" do
    sign_in(@customer)
    get new_app_path
    assert_select "input[name='app[app_type]']", 3
    assert_select "input[name='app[deploy_method]'][value=kamal]", 0
    assert_select "select[name='app[build_venue]']", 0
    assert_select "input[name='app[self_managed]']", 0
  end

  test "the operator's own team still has them" do
    sign_in(@operator)
    get new_app_path
    assert_select "input[name='app[deploy_method]'][value=kamal]", 1
    assert_select "select[name='app[build_venue]']", 1
    assert_select "input[name='app[self_managed][type=checkbox]'], input[type=checkbox][name='app[self_managed]']", 1
  end

  test "an app that already uses Kamal keeps the choice in its form" do
    app = @outside.apps.create!(name: "own-ci", deploy_method: "kamal")
    sign_in(@customer)
    get edit_app_path(app)
    assert_select "input[name='app[deploy_method]'][value=kamal][checked]", 1
  end

  test "an emptied Dockerfile field means the usual place" do
    app = @outside.apps.create!(name: "web", dockerfile_path: "docker/Dockerfile")
    sign_in(@customer)
    patch app_path(app), params: { app: { dockerfile_path: " " } }
    assert_nil app.reload.dockerfile_path
  end

  test "the migrations box is not one of those that a type hides whatever they say" do
    sign_in(@customer)
    get edit_app_path(@outside.apps.create!(name: "web"))
    assert_select "[data-app-type-target=migrations] input[type=checkbox][name='app[migrates]']", 1
    assert_select "[data-app-type-target=rails] input[name='app[migrates]']", 0
  end

  test "a customer creates a Node app in the form" do
    sign_in(@customer)
    post apps_path, params: { app: { name: "next", app_type: "node", deploy_method: "docker", repository_url: "https://github.com/x/y.git" } }
    assert_equal [ "node", "/", false ], @outside.apps.find_by!(name: "next").values_at(:app_type, :health_check_path, :migrates)
  end

  test "an agent creates a Node app with fitting settings, and may set its own" do
    tool = CreateAppTool.new(user: @customer)
    given = { "name" => "next", "app_type" => "node", "deploy_method" => "docker", "repository_url" => "https://github.com/x/y.git" }
    assert_equal [ "node", "/", false ], tool.call(given).value.values_at(:app_type, :health_check_path, :migrates)

    own = tool.call(given.merge("name" => "two", "health_check_path" => "/api/health", "dockerfile_path" => "docker/Dockerfile")).value
    app = App.find(own[:id])
    assert_equal [ "/api/health", "docker/Dockerfile" ], app.values_at(:health_check_path, :dockerfile_path)

    changed = UpdateAppTool.new(user: @customer).call("app_id" => app.id, "health_check_path" => "/ok", "migrates" => true)
    assert_equal [ "/ok", true ], changed.value.values_at(:health_check_path, :migrates)
  end

  test "an agent that asks for Kamal anyway is told why not, and nothing is created" do
    given = { "name" => "k", "deploy_method" => "kamal", "repository_url" => "https://github.com/x/y.git" }
    refused = CreateAppTool.new(user: @customer).call(given)
    assert_not refused.success?
    assert_match(/Kamal .*not available.* Use docker/, refused.error)
    assert_empty @outside.apps.reload
    assert CreateAppTool.new(user: @operator).call(given).success?

    app = @outside.apps.create!(name: "d", deploy_method: "docker")
    assert_not UpdateAppTool.new(user: @customer).call("app_id" => app.id, "deploy_method" => "kamal").success?
    assert app.reload.docker?

    own = @outside.apps.create!(name: "own-ci", deploy_method: "kamal")
    assert UpdateAppTool.new(user: @customer).call("app_id" => own.id, "deploy_method" => "kamal", "notes" => "n").success?
  end

  test "an agent is offered only what its organization can use" do
    offered = ->(org) { ToolRegistry.definitions_for(org).find { |d| d[:name] == "conductor_app" }[:input_schema][:properties] }
    assert_equal %w[docker native], offered.(@outside)[:deploy_method][:enum]
    assert_equal %w[target], offered.(@outside)[:build_venue][:enum]
    assert_equal %w[docker native kamal], offered.(@team)[:deploy_method][:enum], "and the shared definition is untouched"
    assert_equal ToolRegistry.definitions, ToolRegistry.definitions_for(nil)
  end
end
