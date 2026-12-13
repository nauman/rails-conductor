require "test_helper"

class PrivateHttpAppToolTest < ActiveSupport::TestCase
  include ShellBehaviour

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
    with_ssh(stdout: %({"is_reachable":"safe"}\n__CONDUCTOR_HTTP_STATUS__200 23)) do |commands|
      res = tool.call("app_id" => app.id, "method" => "POST", "path" => "/v0/check_email",
                      "body" => { "to_email" => "someone@example.com" })
      assert res.success?, res.error
      assert res.value[:ok]
      assert_equal 200, res.value[:status]
      assert_equal %({"is_reachable":"safe"}), res.value[:body]
      refute res.value[:truncated]

      cmd = commands.first
      assert_includes cmd, "http://127.0.0.1:9095/v0/check_email"
      assert_includes cmd, "-X POST"
      assert_includes cmd, "--data-binary @\"$b\""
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
    with_ssh(stdout: "nope\n__CONDUCTOR_HTTP_STATUS__422 4") do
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
    assert_match(/JSON/, tool.call("app_id" => app.id, "path" => "/", "method" => "POST", "body" => nil).error)
    big = "x" * (PrivateHttpAppTool::MAX_BODY + 1)
    assert_match(/over/, tool.call("app_id" => app.id, "path" => "/", "method" => "POST", "body" => big).error)
  end

  # --- the generated shell, executed (test/support/shell_behaviour.rb) ---------

  # The script the tool would run, captured from a fake SSH connection.
  def script_for(input)
    app = @script_app ||= make_app
    script = nil
    with_ssh(stdout: "") do |commands|
      tool.call({ "app_id" => app.id }.merge(input))
      script = commands.first
    end
    script
  end

  # A bin dir holding a fake curl that records its args and stdin-free body file,
  # writes a response to -o and prints a status, plus links to the real tools the
  # script needs (except those listed in `without`).
  def fake_bin(dir, response:, status: "200", without: [])
    bin = File.join(dir, "bin")
    FileUtils.mkdir_p(bin)
    %w[mktemp rm head printf wc tr base64 cat].each do |tool_name|
      next if without.include?(tool_name)
      real = `command -v #{tool_name}`.strip
      File.symlink(real, File.join(bin, tool_name)) if real.start_with?("/")
    end
    File.write(File.join(bin, "curl"), <<~SH)
      #!/bin/sh
      echo "$@" > "#{dir}/curl-args"
      out=""; body=""
      while [ $# -gt 0 ]; do
        case "$1" in
          -o) out="$2"; shift ;;
          --data-binary) body="${2#@}"; shift ;;
        esac
        shift
      done
      [ -n "$body" ] && /bin/cat "$body" > "#{dir}/curl-body"
      printf '%s' '#{response}' > "$out"
      printf '%s' '#{status}'
    SH
    File.chmod(0o755, File.join(bin, "curl"))
    bin
  end

  test "executed: the POST body reaches curl as JSON, and status and size come back" do
    script = script_for("method" => "POST", "path" => "/v0/check_email",
                        "body" => { "to_email" => "a'b@example.com" })
    in_a_sandbox do |dir|
      bin = fake_bin(dir, response: "ok-body", status: "201")
      out, _err, code = run_shell(script, env: { "PATH" => bin })
      assert_equal 0, code
      assert_equal({ "to_email" => "a'b@example.com" }, JSON.parse(File.read("#{dir}/curl-body")))
      assert_equal "ok-body\n__CONDUCTOR_HTTP_STATUS__201 7", out
      args = File.read("#{dir}/curl-args")
      assert args.start_with?("-q "), "-q must be curl's first argument"
      assert_includes args, "--noproxy *"
    end
  end

  test "executed: a string body is sent as a JSON string" do
    script = script_for("method" => "POST", "path" => "/x", "body" => "true")
    in_a_sandbox do |dir|
      run_shell(script, env: { "PATH" => fake_bin(dir, response: "") })
      assert_equal '"true"', File.read("#{dir}/curl-body")
    end
  end

  test "executed: without a base64 decoder, curl never runs" do
    script = script_for("method" => "POST", "path" => "/x", "body" => { "a" => 1 })
    in_a_sandbox do |dir|
      _out, err, code = run_shell(script, env: { "PATH" => fake_bin(dir, response: "", without: %w[base64]) })
      assert_equal PrivateHttpAppTool::DECODE_FAILED, code
      assert_match(/nothing was sent/, err)
      refute File.exist?("#{dir}/curl-args"), "curl ran without a decoded body"
    end
  end

  test "executed: only MAX_OUTPUT bytes come back, and the size reports the rest" do
    script = script_for("path" => "/big")
    big = "x" * (PrivateHttpAppTool::MAX_OUTPUT + 500)
    in_a_sandbox do |dir|
      out, = run_shell(script, env: { "PATH" => fake_bin(dir, response: big) })
      body, marker = out.split("\n__CONDUCTOR_HTTP_STATUS__")
      assert_equal PrivateHttpAppTool::MAX_OUTPUT, body.bytesize
      assert_equal "200 #{big.bytesize}", marker
    end
  end

  test "a truncated response is flagged" do
    app = make_app
    with_ssh(stdout: "abc\n__CONDUCTOR_HTTP_STATUS__200 99999") do
      res = tool.call("app_id" => app.id, "path" => "/")
      assert res.value[:truncated]
      assert_equal 99_999, res.value[:bytes]
    end
  end

  test "timeout is capped below the proxy budget" do
    assert_includes script_for("path" => "/", "timeout" => 500), "-m 100 "
    assert_includes script_for("path" => "/"), "-m 60 "
  end

  test "is operator-level and not read-only" do
    assert_nil ToolAuthorization.capability_for("conductor_app", "private_http", {})
    refute ToolAuthorization.read_only?("conductor_app", "private_http")
  end
end
