require "test_helper"

class PrivateHttpAppToolTest < ActiveSupport::TestCase
  setup do
    @org = Organization.create_for(User.create!(email: "phttp@example.com"), name: "Acme")
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "s", status: "online", ip_address: "10.0.0.1", ssh_key: key)
  end

  def make_app(method: "docker", domain: nil, port: 9095)
    @org.apps.create!(name: "svc-#{method}-#{port}", slug: "svc-#{method}-#{port}", server: @server,
                      deploy_method: method, domain: domain, port: port,
                      repository_url: "https://example.com/r.git")
  end

  def tool = PrivateHttpAppTool.new(user: nil)

  # Swap SshConnection.new for a fake whose execute_with_status records commands.
  def with_ssh(stdout:, success: true, exit_code: 0, stderr: "")
    commands = []
    fake = Object.new
    fake.define_singleton_method(:execute_with_status) do |cmd|
      commands << cmd
      { success: success, exit_code: exit_code, stdout: stdout, stderr: stderr, output: stdout }
    end
    SshConnection.stub(:new, ->(*) { fake }) { yield commands }
  end

  test "action private_http dispatches to PrivateHttpAppTool" do
    assert_equal PrivateHttpAppTool, ConductorAppTool::ACTIONS["private_http"]
    assert_includes ConductorAppTool::DEFINITION[:input_schema][:properties][:action][:enum], "private_http"
  end

  test "POSTs a JSON body to the loopback port and returns status and body" do
    app = make_app
    with_ssh(stdout: %({"is_reachable":"safe"}\n__CONDUCTOR_HTTP_STATUS__200)) do |commands|
      res = tool.call("app_id" => app.id, "method" => "POST", "path" => "/v0/check_email",
                      "body" => { "to_email" => "someone@example.com" })
      assert res.success?, res.error
      assert res.value[:ok]
      assert_equal 200, res.value[:status]
      assert_equal %({"is_reachable":"safe"}), res.value[:body]

      cmd = commands.first
      assert_includes cmd, "http://127.0.0.1:9095/v0/check_email"
      assert_includes cmd, "-X POST"
      assert_includes cmd, "--data-binary @-"
      # The body never appears in the command, only its base64.
      refute_includes cmd, "someone@example.com"
      assert_includes cmd, Base64.strict_encode64({ "to_email" => "someone@example.com" }.to_json)
    end
  end

  test "a body with shell metacharacters stays inside base64" do
    app = make_app
    evil = %(x'; rm -rf / #$(id)`)
    with_ssh(stdout: "ok\n__CONDUCTOR_HTTP_STATUS__200") do |commands|
      assert tool.call("app_id" => app.id, "method" => "POST", "path" => "/x", "body" => evil).success?
      refute_includes commands.first, "rm -rf"
    end
  end

  test "a non-2xx status is reported, not ok" do
    app = make_app
    with_ssh(stdout: "nope\n__CONDUCTOR_HTTP_STATUS__422") do
      res = tool.call("app_id" => app.id, "path" => "/v0/check_email")
      assert res.success?
      refute res.value[:ok]
      assert_equal 422, res.value[:status]
    end
  end

  test "a connection failure says the app may be down" do
    app = make_app
    with_ssh(stdout: "\n__CONDUCTOR_HTTP_STATUS__000", success: false, exit_code: 7, stderr: "Connection refused") do
      res = tool.call("app_id" => app.id, "path" => "/")
      refute res.value[:ok]
      assert_match(/deployed and up/, res.value[:message])
      assert_equal "Connection refused", res.value[:error]
    end
  end

  test "refuses an app with a domain" do
    res = tool.call("app_id" => make_app(domain: "svc.example.com").id, "path" => "/")
    assert res.failure?
    assert_match(/public/i, res.error)
  end

  test "refuses a non-docker app and an app with no port" do
    assert_match(/docker/, tool.call("app_id" => make_app(method: "native").id, "path" => "/").error)
    assert_match(/no port/, tool.call("app_id" => make_app(port: nil).id, "path" => "/").error)
  end

  test "refuses unsafe paths, methods and bodies" do
    app = make_app
    [ "v0", "/a b", "/x;id", "/x'y", "/$(id)", "/x@evil", "/x#y", "/x\nid" ].each do |path|
      assert tool.call("app_id" => app.id, "path" => path).failure?, "#{path} should be refused"
    end
    assert_match(/GET or POST/, tool.call("app_id" => app.id, "path" => "/", "method" => "DELETE").error)
    assert_match(/GET takes no body/, tool.call("app_id" => app.id, "path" => "/", "body" => { "a" => 1 }).error)
    assert_match(/JSON/, tool.call("app_id" => app.id, "path" => "/", "method" => "POST", "body" => 5).error)
    big = "x" * (PrivateHttpAppTool::MAX_BODY + 1)
    assert_match(/over/, tool.call("app_id" => app.id, "path" => "/", "method" => "POST", "body" => big).error)
  end

  test "is operator-level and not read-only" do
    assert_nil ToolAuthorization.capability_for("conductor_app", "private_http", {})
    refute ToolAuthorization.read_only?("conductor_app", "private_http")
  end
end
