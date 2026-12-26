require "test_helper"

class ContainerSettingsFormTest < ActionDispatch::IntegrationTest
  setup do
    @user = User.create!(email: "owner@example.com")
    @org = Organization.create_for(@user, name: "Acme")
    @org.update!(onboarded_at: Time.current)
    session = Passwordless::Session.create!(authenticatable: @user)
    get "/users/sign_in/#{session.identifier}/#{session.token}"
  end

  test "an app is made from a published image, and its page and form show the settings" do
    post apps_path, params: { app: { name: "Shop", deploy_method: "docker", source_image: "ghcr.io/acme/shop:v1", volumes: "uploads:/uploads\r\ndata:/data",
                                     memory_limit: "1g", cpu_limit: "0.5", pids_limit: "" } }
    app = @org.apps.find_by!(name: "Shop")
    assert_equal [ [ "uploads:/uploads", "data:/data" ], "1g", nil ], [ app.volumes, app.memory_limit, app.pids_limit ]

    get app_path(app)
    assert_response :success
    assert_select "dd", "ghcr.io/acme/shop:v1"
    assert_select "dd", "data:/data"
    assert_select "dd", "1g · 0.5 CPU"
    assert_select "dt", { text: "Dockerfile", count: 0 }
    refute_match(/Deploy on push/, response.body)

    get edit_app_path(app)
    assert_select "textarea[name='app[volumes]']", "uploads:/uploads\ndata:/data"
    patch app_path(app), params: { app: { volumes: "", memory_limit: "" } }
    assert_equal [ [], nil ], [ app.reload.volumes, app.memory_limit ]
  end

  test "a setting that is refused comes back on the form with the reason" do
    post apps_path, params: { app: { name: "Shop", deploy_method: "docker", source_image: "acme/shop", volumes: "/etc:/etc" } }
    assert_response :unprocessable_entity
    assert_select "input[name='app[source_image]'][value='acme/shop']"
    assert_match(/tag or digest/, response.body)
    assert_match(%r{such as uploads:/uploads}, response.body)
  end
end
