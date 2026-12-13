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

  # What the remote script prints: base64 body, then the marker line.
  def remote_out(body, status: 200, rc: 0, bytes: body.bytesize, encrc: 0)
    "#{Base64.strict_encode64(body)}\n#{PrivateHttpAppTool::STATUS_MARKER}#{status} #{bytes} #{rc} #{encrc}"
  end

  # Swap SshConnection.new for a fake whose execute_with_status records commands.
  def with_ssh(stdout:, success: true, exit_code: 0, stderr: "", error: nil)
    commands = []
    fake = Object.new
    fake.define_singleton_method(:error) { error }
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
    with_ssh(stdout: remote_out(%({"is_reachable":"safe"}))) do |commands|
      res = tool.call("app_id" => app.id, "method" => "POST", "path" => "/v0/check_email",
                      "body" => { "to_email" => "someone@example.com" })
      assert res.success?, res.error
      assert res.value[:ok]
      assert_equal "sent", res.value[:request]
      assert_equal 200, res.value[:status]
      assert_equal %({"is_reachable":"safe"}), res.value[:body]
      refute res.value[:truncated]

      cmd = commands.first
      assert_includes cmd, "http://127.0.0.1:9095/v0/check_email"
      assert_includes cmd, "-X POST"
      refute_includes cmd, "someone@example.com"
      assert_includes cmd, Base64.strict_encode64({ "to_email" => "someone@example.com" }.to_json)
    end
  end

  test "a multibyte response survives intact; non-UTF-8 comes back as base64" do
    app = make_app
    with_ssh(stdout: remote_out("naïve — ✓")) do
      assert_equal "naïve — ✓", tool.call("app_id" => app.id, "path" => "/").value[:body]
    end
    binary = "\xFF\xFE\x00".b
    with_ssh(stdout: remote_out(binary)) do
      res = tool.call("app_id" => app.id, "path" => "/")
      assert_equal "base64", res.value[:body_encoding]
      assert_equal binary, Base64.decode64(res.value[:body])
    end
  end

  test "a non-2xx status is reported, not ok" do
    app = make_app
    with_ssh(stdout: remote_out("nope", status: 422)) do
      res = tool.call("app_id" => app.id, "path" => "/v0/check_email")
      refute res.value[:ok]
      assert_equal 422, res.value[:status]
      assert_equal "sent", res.value[:request]
    end
  end

  test "nothing listening: not_sent" do
    app = make_app
    with_ssh(stdout: remote_out("", status: "000", rc: 7), success: false, exit_code: 7, stderr: "Connection refused") do
      res = tool.call("app_id" => app.id, "method" => "POST", "path" => "/", "body" => { "a" => 1 })
      assert_equal "not_sent", res.value[:request]
      assert_match(/nothing was sent/, res.value[:message])
    end
  end

  # SshConnection#failure_result's real contract: exit 1, empty output, the
  # reason only in #error.
  test "SSH that never connected: not_sent, with the SSH reason" do
    app = make_app
    with_ssh(stdout: "", success: false, exit_code: 1, error: "Authentication failed: nauman@10.0.0.1") do
      res = tool.call("app_id" => app.id, "method" => "POST", "path" => "/", "body" => { "a" => 1 })
      assert_equal "not_sent", res.value[:request]
      assert_match(/could not open SSH/, res.value[:message])
      assert_match(/Authentication failed/, res.value[:error])
    end
  end

  test "SSH that dropped mid-command: uncertain" do
    app = make_app
    with_ssh(stdout: "", success: false, exit_code: 1, error: "SSH error: connection closed by remote host") do
      res = tool.call("app_id" => app.id, "method" => "POST", "path" => "/", "body" => { "a" => 1 })
      assert_equal "uncertain", res.value[:request]
    end
  end

  test "a response that could not be encoded is not ok, but the request was sent" do
    app = make_app
    with_ssh(stdout: remote_out("", status: 200, bytes: 50, encrc: 1)) do
      res = tool.call("app_id" => app.id, "path" => "/")
      refute res.value[:ok]
      assert_equal "sent", res.value[:request]
      assert res.value[:truncated]
      assert_match(/could not be encoded/, res.value[:message])
    end
  end

  test "a POST timeout is uncertain, and a cut-off answer keeps its status" do
    app = make_app
    with_ssh(stdout: remote_out("", status: "000", rc: 28), success: false, exit_code: 28) do
      res = tool.call("app_id" => app.id, "method" => "POST", "path" => "/", "body" => { "a" => 1 })
      assert_equal "uncertain", res.value[:request]
      assert_match(/may or may not/, res.value[:message])
    end
    with_ssh(stdout: remote_out("part", status: 200, rc: 18), success: false, exit_code: 18) do
      res = tool.call("app_id" => app.id, "method" => "POST", "path" => "/", "body" => { "a" => 1 })
      assert_equal "sent", res.value[:request]
      assert_equal 200, res.value[:status]
      assert_match(/did not arrive whole/, res.value[:message])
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
      assert tool.call("app_id" => app.id, "path" => path).failure?, "#{path.inspect} should be refused"
    end
    assert_match(/GET or POST/, tool.call("app_id" => app.id, "path" => "/", "method" => "DELETE").error)
    assert_match(/GET takes no body/, tool.call("app_id" => app.id, "path" => "/", "body" => { "a" => 1 }).error)
    assert_match(/JSON/, tool.call("app_id" => app.id, "path" => "/", "method" => "POST", "body" => nil).error)
    big = "x" * (PrivateHttpAppTool::MAX_BODY + 1)
    assert_match(/over/, tool.call("app_id" => app.id, "path" => "/", "method" => "POST", "body" => big).error)
  end

  # --- audit log ------------------------------------------------------------

  test "the audit log keeps no body and no query values, but the caller gets them" do
    app = make_app
    secret_reply = %({"api_key_like":"sk-live-abc"})
    with_ssh(stdout: remote_out(secret_reply)) do
      input = { "action" => "private_http", "app_id" => app.id, "method" => "POST",
                "path" => "/v0/check?email=someone%40example.com", "body" => { "to_email" => "someone@example.com" } }
      result = ConductorAppTool.new(user: nil).call(input)
      assert_equal secret_reply, result.value[:body]

      McpCall.record(tool_name: "conductor_app", arguments: input, result: result, duration_ms: 1)
      call = McpCall.recent.first
      stored = call.arguments.to_json + call.result.to_s
      refute_includes stored, "someone"
      refute_includes stored, "sk-live-abc"
      assert_includes stored, "?[OMITTED]"
      assert_includes call.result, '"status":200'
    end
  end

  test "a refused path's whole query stays out of the audit log" do
    input = { "action" => "private_http", "app_id" => make_app.id, "path" => "/search?q=another example&email=me" }
    result = ConductorAppTool.new(user: nil).call(input)
    assert result.failure?
    McpCall.record(tool_name: "conductor_app", arguments: input, result: result, duration_ms: 1)
    stored = McpCall.recent.first.arguments.to_json
    refute_includes stored, "example"
    refute_includes stored, "email=me"
  end

  test "a refused call's body stays out of the audit log too" do
    input = { "action" => "private_http", "app_id" => make_app.id, "path" => "/", "body" => { "to_email" => "x@example.com" } }
    result = ConductorAppTool.new(user: nil).call(input)
    assert result.failure?
    McpCall.record(tool_name: "conductor_app", arguments: input, result: result, duration_ms: 1)
    refute_includes McpCall.recent.first.arguments.to_json, "x@example.com"
  end

  # --- the generated shell, executed (test/support/shell_behaviour.rb) ---------

  def script_for(input)
    app = @script_app ||= make_app
    script = nil
    with_ssh(stdout: "") do |commands|
      tool.call({ "app_id" => app.id }.merge(input))
      script = commands.first
    end
    script
  end

  # A bin dir with a fake curl that records its args and body file, runs
  # `write` (shell) to produce the response into -o, and prints `status`; plus
  # links to the real tools the script needs, except those in `without`.
  def fake_bin(dir, write: ":", status: "200", without: [])
    bin = File.join(dir, "bin")
    FileUtils.mkdir_p(bin)
    %w[mktemp rm head printf wc tr base64 cat].each do |name|
      next if without.include?(name)
      real = `command -v #{name}`.strip
      File.symlink(real, File.join(bin, name)) if real.start_with?("/")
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
      # Real curl dies on SIGXFSZ past ulimit -f; the fake passes the death on.
      { #{write}; } > "$out" || exit $?
      printf '%s' '#{status}'
    SH
    File.chmod(0o755, File.join(bin, "curl"))
    bin
  end

  def parse_out(out)
    body, marker = out.split("\n#{PrivateHttpAppTool::STATUS_MARKER}")
    [ Base64.decode64(body.to_s), marker ]
  end

  test "executed: the POST body reaches curl as JSON; body, status and size come back" do
    script = script_for("method" => "POST", "path" => "/v0/check_email",
                        "body" => { "to_email" => "a'b@example.com" })
    in_a_sandbox do |dir|
      out, _err, code = run_shell(script, env: { "PATH" => fake_bin(dir, write: "printf 'ok-✓'", status: "201") })
      assert_equal 0, code
      assert_equal({ "to_email" => "a'b@example.com" }, JSON.parse(File.read("#{dir}/curl-body")))
      body, marker = parse_out(out)
      assert_equal "ok-✓", body.force_encoding("UTF-8")
      assert_equal "201 #{'ok-✓'.bytesize} 0 0", marker
      args = File.read("#{dir}/curl-args")
      assert args.start_with?("-q "), "-q must be curl's first argument"
      assert_includes args, "--noproxy *"
    end
  end

  test "executed: a string body is sent as a JSON string" do
    script = script_for("method" => "POST", "path" => "/x", "body" => "true")
    in_a_sandbox do |dir|
      run_shell(script, env: { "PATH" => fake_bin(dir) })
      assert_equal '"true"', File.read("#{dir}/curl-body")
    end
  end

  test "executed: without base64, curl never runs" do
    script = script_for("method" => "POST", "path" => "/x", "body" => { "a" => 1 })
    in_a_sandbox do |dir|
      _out, err, code = run_shell(script, env: { "PATH" => fake_bin(dir, without: %w[base64]) })
      assert_equal PrivateHttpAppTool::NO_BASE64, code
      assert_match(/nothing was sent/, err)
      refute File.exist?("#{dir}/curl-args"), "curl ran without a decoded body"
    end
  end

  test "executed: only MAX_OUTPUT bytes come back, and the size reports the rest" do
    script = script_for("path" => "/big")
    n = PrivateHttpAppTool::MAX_OUTPUT + 500
    in_a_sandbox do |dir|
      out, = run_shell(script, env: { "PATH" => fake_bin(dir, write: "head -c #{n} /dev/zero") })
      body, marker = parse_out(out)
      assert_equal PrivateHttpAppTool::MAX_OUTPUT, body.bytesize
      assert_equal "200 #{n} 0 0", marker
    end
  end

  test "executed: a response past MAX_DOWNLOAD is stopped at the cap" do
    script = script_for("path" => "/stream")
    over = PrivateHttpAppTool::MAX_DOWNLOAD + 1024 * 1024
    in_a_sandbox do |dir|
      out, _err, code = run_shell(script, env: { "PATH" => fake_bin(dir, write: "head -c #{over} /dev/zero") })
      _body, marker = parse_out(out)
      written = marker.split[1].to_i
      assert_operator written, :<=, PrivateHttpAppTool::MAX_DOWNLOAD
      assert_equal 153, code
      assert_equal "153", marker.split[2]
    end
  end

  test "executed: a body that does not decode never reaches curl" do
    script = script_for("method" => "POST", "path" => "/x", "body" => { "a" => 1 })
    in_a_sandbox do |dir|
      bin = fake_bin(dir)
      File.delete(File.join(bin, "base64"))
      File.write(File.join(bin, "base64"), "#!/bin/sh\nexit 1\n")
      File.chmod(0o755, File.join(bin, "base64"))
      _out, err, code = run_shell(script, env: { "PATH" => bin })
      assert_equal PrivateHttpAppTool::DECODE_FAILED, code
      assert_match(/nothing was sent/, err)
      refute File.exist?("#{dir}/curl-args")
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
