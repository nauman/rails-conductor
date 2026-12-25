require "test_helper"

class DomainRouteRequestTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  def sign_in(user)
    ps = Passwordless::Session.create!(authenticatable: user)
    get "/users/sign_in/#{ps.identifier}/#{ps.token}"
  end

  setup do
    @user, @org = signed_up_tenant(email: "domains@example.com", trust_level: "trusted")
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "8.8.8.8", ssh_key: key, ssh_user: "deploy", ownership_verified_at: Time.current, edge_type: "kamal_proxy")
    @shop = @org.apps.create!(name: "shop", server: @server, deploy_method: "docker", container_id: "1a2b3c4d5e6f")
    sign_in(@user)
  end

  test "saving the domain in the form starts its route, and the page says so" do
    assert_enqueued_with(job: DomainRouteJob) { patch app_path(@shop), params: { app: { domain: "shop.example.com" } } }
    follow_redirect!
    assert_match "Setting up shop.example.com", response.body
  end

  test "an app that runs with no domain says that nobody can open it" do
    get app_path(@shop)
    assert_match "This app has no domain, so nothing outside box can open it.", response.body

    @shop.update_columns(container_id: nil)
    get app_path(@shop)
    assert_no_match "This app has no domain", response.body
  end

  test "a failed route is explained and can be tried again" do
    @shop.update_columns(domain: "shop.example.com", route_status: "failed", route_detail: "The proxy did not get a healthy answer.")
    get app_path(@shop)
    assert_match "The proxy did not get a healthy answer.", response.body
    assert_enqueued_with(job: DomainRouteJob) { post route_domain_app_path(@shop) }
  end

  test "another organization cannot ask for this app's route" do
    stranger, = signed_up_tenant(email: "stranger@example.com", trust_level: "trusted")
    sign_in(stranger)
    assert_no_enqueued_jobs(only: DomainRouteJob) { post route_domain_app_path(@shop) }
    assert_response :not_found
  end

  test "an agent sets the domain, and sends it again to retry" do
    tool = UpdateAppTool.new(user: @user)
    2.times do
      assert_enqueued_with(job: DomainRouteJob) do
        result = tool.call("app_id" => @shop.id, "domain" => "shop.example.com")
        assert_equal "pending", result.value[:route]
      end
      clear_enqueued_jobs
    end
    refute AddDomainTool.new(user: @user).call("server_id" => @server.id, "domain" => "x.example.com", "upstream" => "localhost:3000").success?
  end
end
