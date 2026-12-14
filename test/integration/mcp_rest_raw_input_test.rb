require "test_helper"

# The REST transport passes the tool input through as sent. Rails params
# deep-munge would turn [1,null,3] into [1,3], silently changing a payload such
# as private_http's body.
class McpRestRawInputTest < ActionDispatch::IntegrationTest
  setup do
    user = User.create!(email: "raw@example.com")
    @org = Organization.create_for(user, name: "Raw")
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    server = @org.servers.create!(name: "s", status: "online", ip_address: "10.0.0.1", ssh_key: key)
    @svc = @org.apps.create!(name: "svc", slug: "svc", server: server, deploy_method: "docker",
                             port: 9095, repository_url: "https://example.com/r.git")
    @token, = ApiToken.generate(user: user, name: "mcp", organization: @org)
  end

  test "a JSON body with nulls in an array reaches the app unchanged" do
    commands = []
    uploads = []
    fake = Object.new
    fake.define_singleton_method(:error) { nil }
    fake.define_singleton_method(:upload_content) { |content, _path, mode:| uploads << content; true }
    fake.define_singleton_method(:execute_with_status) do |cmd|
      commands << cmd
      { success: true, exit_code: 0, stdout: "\\n__CONDUCTOR_HTTP__200 0 0 0", stderr: "", output: "" }
    end

    SshConnection.stub(:new, ->(*) { fake }) do
      post "/mcp/call",
           params: { name: "conductor_app",
                     input: { action: "private_http", app_id: @svc.id, method: "POST", path: "/x", body: [ 1, nil, 3 ] } },
           headers: { "Authorization" => "Bearer #{@token}" }, as: :json
    end

    assert_response :success
    assert_includes uploads.first, %(data-binary = "[1,null,3]")
  end
end
