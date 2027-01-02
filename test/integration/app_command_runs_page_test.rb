require "test_helper"

class AppCommandRunsPageTest < ActionDispatch::IntegrationTest
  setup do
    @org = Organization.create!(name: "Acme")
    @shop = @org.apps.create!(name: "shop", repository_url: "https://example.com/shop.git", deploy_method: "docker")
    AppCommandRun.create!(organization: @org, app: @shop, app_name: "shop", command: [ "marker-program", "--x" ], status: "succeeded", exit_code: 0)
  end

  def page_for(role)
    user = User.create!(email: "#{role}@example.com")
    @org.add_member(user, role: role)
    @org.update_columns(onboarded_at: Time.current)
    session = Passwordless::Session.create!(authenticatable: user)
    get "/users/sign_in/#{session.identifier}/#{session.token}"
    get app_path(@shop)
    assert_response :success
    response.body
  end

  test "an owner sees the commands run in the app" do
    assert_includes page_for(:owner), "marker-program"
  end

  test "editors and members do not" do
    refute_includes page_for(:editor), "marker-program"
    refute_includes page_for(:member), "marker-program"
  end

  test "the page shows this app's commands only" do
    other_org = Organization.create!(name: "Other")
    [ @org, other_org ].each_with_index do |org, i|
      app = org.apps.create!(name: "other", slug: "other-#{i}", repository_url: "https://example.com/o.git", deploy_method: "docker")
      AppCommandRun.create!(organization: org, app: app, app_name: "other", command: [ "foreign-program" ], status: "succeeded")
    end

    refute_includes page_for(:owner), "foreign-program"
  end

  # Over the real endpoints, which log the parameters before they look at the token: what Rails writes to its own log must not have the command either.
  test "the command stays out of the request log" do
    arguments = { action: "runner", app_id: @shop.id, command: [ "echo", "typed-secret" ] }
    log = StringIO.new
    Rails.logger.broadcast_to(listener = ActiveSupport::Logger.new(log))
    post "/mcp", params: { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "conductor_app", arguments: arguments } }, as: :json
    post "/mcp/call", params: { name: "conductor_app", input: arguments }, as: :json
    post "/mcp/call?#{{ name: "conductor_app", input: arguments }.to_query}"

    assert_equal 3, log.string.scan("Started POST").size
    assert_includes log.string, "FILTERED"
    refute_includes log.string, "typed-secret"
  ensure
    Rails.logger.stop_broadcasting_to(listener)
  end
end
