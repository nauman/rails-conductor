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

  def stub_const(mod, name, value)
    old = mod.const_get(name)
    mod.send(:remove_const, name)
    mod.const_set(name, value)
    yield
  ensure
    mod.send(:remove_const, name)
    mod.const_set(name, old)
  end

  # Request files script_for wrote that no executed script deleted.
  teardown do
    Array(@written_request_files).each { |f| FileUtils.rm_f(f) }
  end

  # What the remote script prints: base64 body, then the marker line.
  def remote_out(body, status: 200, rc: 0, bytes: body.bytesize, encrc: 0)
    "#{PrivateHttpAppTool::BODY_MARKER}#{Base64.strict_encode64(body)}\n" \
      "#{PrivateHttpAppTool::STATUS_MARKER}#{status} #{bytes} #{rc} #{encrc}"
  end

  # Swap SshConnection.new for a fake: uploads are kept in @uploads (path =>
  # content), commands are recorded and answered with the given result.
  def with_ssh(stdout:, success: true, exit_code: 0, stderr: "", error: nil, upload_ok: true)
    commands = []
    @uploads = {}
    @executed = []
    uploads = @uploads
    executed = @executed
    fake = Object.new
    current_error = error
    fake.define_singleton_method(:error) { current_error }
    # Like SshConnection#execute: resets the error before it runs.
    fake.define_singleton_method(:execute) { |cmd| current_error = nil; executed << cmd; "" }
    fake.define_singleton_method(:upload_content) do |content, path, mode:|
      uploads[path] = [ content, mode ]
      upload_ok
    end
    fake.define_singleton_method(:execute_with_status) do |cmd|
      commands << cmd
      { success: success, exit_code: exit_code, stdout: stdout, stderr: stderr, output: stdout }
    end
    SshConnection.stub(:new, ->(*) { fake }) { yield commands }
  end

  # The curl config's data-binary value, unescaped.
  def config_body(config)
    raw = config[/^data-binary = "(.*)"$/, 1] or return nil
    raw.gsub(/\\(.)/, '\1')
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
      assert_equal false, res.value[:truncated]

      cmd = commands.first
      path, (config, mode) = @uploads.first
      assert_equal 0o600, mode
      assert_match(%r{\A/tmp/conductor-http-\h{32}\.curlrc\z}, path)
      assert_includes cmd, path
      assert_includes cmd, "-X POST"
      assert_includes config, %(url = "http://127.0.0.1:9095/v0/check_email")
      assert_equal({ "to_email" => "someone@example.com" }, JSON.parse(config_body(config)))
      # The request is in the uploaded file only, never in the command.
      refute_includes cmd, "someone"
      refute_includes cmd, "check_email"
    end
  end

  test "a failed upload sends nothing, cleans up, and keeps the upload's error" do
    app = make_app
    with_ssh(stdout: "", upload_ok: false, error: "Upload failed: disk full") do |commands|
      res = tool.call("app_id" => app.id, "method" => "POST", "path" => "/", "body" => { "a" => 1 })
      assert_equal "not_sent", res.value[:request]
      assert_empty commands
      assert_match(/could not upload/, res.value[:message])
      assert_equal "Upload failed: disk full", res.value[:error]
      assert_equal [ "rm -f '#{@uploads.keys.first}'" ], @executed
    end
  end

  test "a script that never reported has its request file removed from Conductor's side" do
    app = make_app
    with_ssh(stdout: "", success: false, exit_code: 1, error: "SSH error: connection closed") do
      tool.call("app_id" => app.id, "method" => "POST", "path" => "/", "body" => { "a" => 1 })
      assert_equal [ "rm -f '#{@uploads.keys.first}'" ], @executed
    end
    with_ssh(stdout: remote_out("ok")) do
      tool.call("app_id" => app.id, "path" => "/")
      assert_empty @executed, "a script that reported cleans up after itself"
    end
  end

  test "a failed command's error never carries the response output" do
    app = make_app
    out = remote_out("secret-response", status: 200, rc: 153)
    with_ssh(stdout: out, success: false, exit_code: 153, stderr: "", error: out) do
      res = tool.call("app_id" => app.id, "path" => "/")
      assert_nil res.value[:error]
      refute_includes PrivateHttpAppTool.audit_result(res.value).to_json, "secret-response"
    end
  end

  test "delivery state follows the framed curl exit, not the SSH one" do
    app = make_app
    with_ssh(stdout: remote_out("", status: "000", rc: 7)) do # SSH said 0
      assert_equal "not_sent", tool.call("app_id" => app.id, "method" => "POST", "path" => "/", "body" => 1).value[:request]
    end
    with_ssh(stdout: "") do # SSH success, no frame: no evidence either way
      assert_equal "uncertain", tool.call("app_id" => app.id, "path" => "/").value[:request]
    end
  end

  test "within stops waiting at the deadline, even if the block never returns" do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_equal :deadline, tool.send(:within, 0.2) { sleep 3 }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1
    assert_equal 42, tool.send(:within, 1) { 42 }
  end

  test "within: a worker that finishes late runs its cleanup; one in time does not" do
    cleaned = Queue.new
    assert_equal :deadline, tool.send(:within, 0.1, on_late: -> { cleaned << :late }) { sleep 0.4; true }
    assert_equal :late, Timeout.timeout(2) { cleaned.pop }

    ran = false
    assert_equal true, tool.send(:within, 1, on_late: -> { ran = true }) { true }
    refute ran
  end

  test "within: an abandoned worker is not left running forever" do
    t = tool
    stub_const(PrivateHttpAppTool, :WORKER_GRACE, 0.2) do
      worker = Queue.new
      assert_equal :deadline, t.send(:within, 0.1) { worker << Thread.current; sleep 10 }
      thread = worker.pop
      begin
        thread.join(2)
      rescue Timeout::Error
        nil # join re-raises how the worker ended: the timeout is the point
      end
      refute thread.alive?, "the abandoned worker should end at seconds + WORKER_GRACE"
    end
  end

  test "a malformed app_name is refused" do
    res = tool.call("app_name" => [ "missing", "svc" ], "path" => "/")
    assert res.failure?
    assert_match(/single name/, res.error)
  end

  test "a run past the deadline is uncertain" do
    app = make_app
    fake = Object.new
    fake.define_singleton_method(:error) { nil }
    fake.define_singleton_method(:upload_content) { |*, **| true }
    fake.define_singleton_method(:execute) { |_| "" }
    fake.define_singleton_method(:execute_with_status) { |_| sleep 3 }
    t = tool
    # Real `within`, with every deadline shortened to 0.2s.
    real = t.method(:within)
    t.define_singleton_method(:within) { |_seconds, **kw, &blk| real.call(0.2, **kw, &blk) }
    SshConnection.stub(:new, ->(*) { fake }) do
      res = t.call("app_id" => app.id, "method" => "POST", "path" => "/", "body" => 1)
      assert_equal "uncertain", res.value[:request]
      assert_match(/deadline/, res.value[:error])
    end
  end

  test "a malformed app_id is refused" do
    make_app
    [ [ 1, 2 ], "1 OR 1=1", { "x" => 1 } ].each do |bad|
      res = tool.call("app_id" => bad, "path" => "/")
      assert res.failure?, "#{bad.inspect} should be refused"
      assert_match(/single app id/, res.error)
    end
  end

  test "a temp-file failure is reported as such" do
    app = make_app
    with_ssh(stdout: "", success: false, exit_code: PrivateHttpAppTool::NO_TEMP, error: "Remote command failed") do
      res = tool.call("app_id" => app.id, "path" => "/")
      assert_equal "not_sent", res.value[:request]
      assert_match(/temp files/, res.value[:message])
    end
  end

  test "a non-finite number is refused rather than sent as null" do
    app = make_app
    res = tool.call("app_id" => app.id, "method" => "POST", "path" => "/", "body" => { "n" => [ 1, Float::INFINITY ] })
    assert res.failure?
    assert_match(/finite/, res.error)
  end

  test "a framed curl failure is honoured even if SSH reports success" do
    app = make_app
    with_ssh(stdout: remote_out("part", status: 200, rc: 18)) do
      res = tool.call("app_id" => app.id, "path" => "/")
      refute res.value[:ok]
      assert_equal true, res.value[:truncated]
      assert_match(/did not arrive whole \(curl exit 18\)/, res.value[:message])
    end
  end

  test "an ambiguous app name is refused" do
    other = Organization.create_for(User.create!(email: "o2@example.com"), name: "Other")
    make_app
    other.apps.create!(name: "svc-docker-9095", slug: "svc-other", deploy_method: "docker", port: 9095,
                       repository_url: "https://example.com/r.git")
    res = tool.call("app_name" => "svc-docker-9095", "path" => "/")
    assert res.failure?
    assert_match(/pass app_id/, res.error)
  end

  test "a login banner before the frame is ignored" do
    app = make_app
    with_ssh(stdout: "Welcome to the box\n#{remote_out('ok')}") do
      res = tool.call("app_id" => app.id, "path" => "/")
      assert res.value[:ok]
      assert_equal "ok", res.value[:body]
    end
  end

  test "a frame whose size does not match is not reported whole" do
    app = make_app
    with_ssh(stdout: remote_out("ok", bytes: 5)) do
      res = tool.call("app_id" => app.id, "path" => "/")
      refute res.value[:ok]
      assert_equal true, res.value[:truncated]
    end
    with_ssh(stdout: "#{PrivateHttpAppTool::BODY_MARKER}not base64!\n#{PrivateHttpAppTool::STATUS_MARKER}200 2 0 0") do
      refute tool.call("app_id" => app.id, "path" => "/").value[:ok]
    end
  end

  test "an incomplete marker is not reported as a whole response" do
    app = make_app
    with_ssh(stdout: "#{PrivateHttpAppTool::BODY_MARKER}#{Base64.strict_encode64('x')}\n#{PrivateHttpAppTool::STATUS_MARKER}200") do
      res = tool.call("app_id" => app.id, "path" => "/")
      refute res.value[:ok]
      assert_equal true, res.value[:truncated]
    end
  end

  test "SSH that timed out is uncertain, not unsent" do
    app = make_app
    with_ssh(stdout: "", success: false, exit_code: 1, error: "Connection timed out: read") do
      res = tool.call("app_id" => app.id, "method" => "POST", "path" => "/", "body" => { "a" => 1 })
      assert_equal "uncertain", res.value[:request]
    end
  end

  test "a body with quotes, backslashes and newlines survives the config quoting" do
    app = make_app
    nasty = { "s" => "a\"b\\c\nd'e $(id) `x`" }
    with_ssh(stdout: remote_out("")) do
      tool.call("app_id" => app.id, "method" => "POST", "path" => "/x", "body" => nasty)
      config = @uploads.values.first.first
      assert_equal nasty, JSON.parse(config_body(config))
      assert_equal 1, config.lines.grep(/^data-binary/).size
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
      assert_equal true, res.value[:truncated]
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
      assert_equal true, res.value[:truncated]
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

  test "the Rails log filter hides private_http bodies and query values on both transports" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    rest = { "name" => "conductor_app", "input" => { "action" => "private_http", "path" => "/v0/x?email=me",
                                                    "body" => { "to_email" => "someone@example.com" } } }
    rpc = { "params" => { "arguments" => rest["input"].deep_dup } }
    [ rest["input"], rpc["params"]["arguments"] ].zip([ filter.filter(rest)["input"], filter.filter(rpc)["params"]["arguments"] ]).each do |_orig, filtered|
      refute_includes filtered.to_json, "someone"
      refute_includes filtered.to_json, "email=me"
      assert_equal "/v0/x?[FILTERED]", filtered["path"]
    end
  end

  test "the Rails log filter also covers nested query-string keys" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    filtered = filter.filter("input[body]" => %({"to_email":"someone@example.com"}), "input[path]" => "/v0/x?email=me")
    refute_includes filtered.to_json, "someone"
    refute_includes filtered.to_json, "email=me"

    env = Rack::MockRequest.env_for("/mcp/call?name=conductor_app&input%5Bbody%5D=someone%40example.com" \
                                    "&input%5Bpath%5D=%2Fx%3Femail%3Dme").merge(Rails.application.env_config)
    logged = ActionDispatch::Request.new(env).filtered_path
    refute_includes logged, "someone"
    refute_includes logged, "email"
  end

  # --- headers filled in from the app's environment ---------------------------

  test "a header's value comes from the app's variable, by way of the request file only" do
    app = make_app
    value = %q(s3cr"et\\x)
    app.env_variables.create!(key: "API_KEY", value: value, secret: true)
    echoed = %({"raw":"#{value}","json":#{value.to_json}})
    with_ssh(stdout: remote_out(echoed)) do |commands|
      input = { "app_id" => app.id, "path" => "/", "headers_from_env" => { "X-Api-Key" => "API_KEY" } }
      res = tool.call(input)
      assert res.success?, res.error
      config, mode = @uploads.values.first
      assert_equal 0o600, mode
      line = config[/^header = "(X-Api-Key.*)"$/, 1]
      assert_equal "X-Api-Key: #{value}", line.gsub(/\\(.)/, '\1')
      refute_includes commands.join, "s3cr"
      refute_includes res.value.to_json, "s3cr", "an app that echoes its request must not show the value"
      assert_equal({ "X-Api-Key" => "API_KEY" }, PrivateHttpAppTool.audit_arguments(input)["headers_from_env"])
    end
  end

  test "a value in an answer that is not text is removed too" do
    app = make_app
    app.env_variables.create!(key: "API_KEY", value: "s3cret")
    with_ssh(stdout: remote_out("\xFFs3cret\xFE".b)) do
      res = tool.call("app_id" => app.id, "path" => "/", "headers_from_env" => { "X-Api-Key" => "API_KEY" })
      assert_equal "base64", res.value[:body_encoding]
      assert_equal "\xFF[REDACTED]\xFE".b, Base64.strict_decode64(res.value[:body])
    end
  end

  test "headers that could change the request, and variables the app does not run with, are refused" do
    app = make_app
    other = make_app(port: 9096)
    other.env_variables.create!(key: "THEIRS", value: "x")
    app.env_variables.create!(key: "OK", value: "x")
    app.env_variables.create!(key: "TWO_LINES", value: "a\nHost: evil")
    app.migration_env_variables.create!(key: "MIGRATOR", value: "x")
    [ { "Host" => "OK" }, { "content-length" => "OK" }, { "X: a" => "OK" }, { "X\nY" => "OK" }, { "" => "OK" }, { "X" => "THEIRS" },
      { "X" => "MIGRATOR" }, { "X" => "TWO_LINES" }, { "X" => "NONE" }, { "X" => 1 }, "X: OK", [ "X" ],
      (1..11).to_h { |n| [ "X-#{n}", "OK" ] } ].each do |headers|
      with_ssh(stdout: "") do |commands|
        refute tool.call("app_id" => app.id, "path" => "/", "headers_from_env" => headers).success?, headers.inspect
        assert_empty commands
        assert_empty @uploads
      end
    end
  end

  # --- the generated shell, executed (test/support/shell_behaviour.rb) ---------

  # The script the tool would run, with its uploaded request file written where
  # the script expects it (the script deletes it on exit).
  def script_for(input)
    app = @script_app ||= make_app
    script = nil
    with_ssh(stdout: "") do |commands|
      tool.call({ "app_id" => app.id }.merge(input))
      script = commands.first
    end
    @uploads.each { |path, (content, _)| File.write(path, content) }
    (@written_request_files ||= []).concat(@uploads.keys)
    @request_file = @uploads.keys.first
    script
  end

  # A bin dir with a fake curl that records its args and body file, runs
  # `write` (shell) to produce the response into -o, and prints `status`; plus
  # links to the real tools the script needs, except those in `without`.
  def fake_bin(dir, write: ":", status: "200", without: [], published: "127.0.0.1:9095", service: nil, docker_fails: false, revision: nil)
    bin = File.join(dir, "bin")
    FileUtils.mkdir_p(bin)
    %w[sh mktemp rm head printf wc tr base64 cat grep].each do |name|
      next if without.include?(name)
      real = `command -v #{name}`.strip
      File.symlink(real, File.join(bin, name)) if real.start_with?("/")
    end
    unless without.include?("docker")
      service ||= @script_app.resource_key
      File.write(File.join(bin, "docker"), <<~SH)
        #!/bin/sh
        #{docker_fails ? 'echo "Cannot connect to the Docker daemon" >&2; exit 1' : ':'}
        case "$1" in
          ps) [ "$4 $6" = "label=service=#{service} label=conductor.infra_revision=#{revision || @script_app.infra_revision.to_i}" ] && echo cid123
              exit 0 ;; # no match is still success
          port) [ "$2" = cid123 ] && echo '#{published.include?("/") ? published : "8080/tcp -> #{published}"}' ;;
        esac
      SH
      File.chmod(0o755, File.join(bin, "docker"))
    end
    unless without.include?("timeout")
      File.write(File.join(bin, "timeout"), "#!/bin/sh\nshift\nexec \"$@\"\n")
      File.chmod(0o755, File.join(bin, "timeout"))
    end
    File.write(File.join(bin, "curl"), <<~SH)
      #!/bin/sh
      echo "$@" > "#{dir}/curl-args"
      out=""
      while [ $# -gt 0 ]; do
        case "$1" in
          -o) out="$2"; shift ;;
          -K) /bin/cat "$2" > "#{dir}/curl-config"; shift ;;
        esac
        shift
      done
      # Real curl dies on SIGXFSZ past ulimit -f; the fake passes the death on.
      { #{write}; } > "$out" || exit $?
      printf '%s' '#{status}'
    SH
    File.chmod(0o755, File.join(bin, "curl"))
    bin
  end

  def parse_out(out)
    body, marker = out.split("\n#{PrivateHttpAppTool::STATUS_MARKER}")
    [ Base64.strict_decode64(body.to_s.delete_prefix(PrivateHttpAppTool::BODY_MARKER)), marker ]
  end

  test "executed: the POST body reaches curl as JSON; body, status and size come back" do
    script = script_for("method" => "POST", "path" => "/v0/check_email",
                        "body" => { "to_email" => "a'b@example.com" })
    in_a_sandbox do |dir|
      out, _err, code = run_shell(script, env: { "PATH" => fake_bin(dir, write: "printf 'ok-✓'", status: "201") })
      assert_equal 0, code
      assert_equal({ "to_email" => "a'b@example.com" }, JSON.parse(config_body(File.read("#{dir}/curl-config"))))
      refute File.exist?(@request_file), "the request file must be deleted"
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
      assert_equal '"true"', config_body(File.read("#{dir}/curl-config"))
    end
  end

  test "executed: without base64, curl never runs" do
    script = script_for("method" => "POST", "path" => "/x", "body" => { "a" => 1 })
    in_a_sandbox do |dir|
      # The guard runs before anything else, so the file is left for cleanup.
      _out, err, code = run_shell(script, env: { "PATH" => fake_bin(dir, without: %w[base64]) })
      assert_equal PrivateHttpAppTool::NO_TOOLS, code
      assert_match(/nothing was sent/, err)
      refute File.exist?("#{dir}/curl-args"), "curl ran without base64"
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

  test "executed: without curl, nothing was sent (not uncertain)" do
    script = script_for("method" => "POST", "path" => "/x", "body" => { "a" => 1 })
    in_a_sandbox do |dir|
      bin = fake_bin(dir)
      File.delete(File.join(bin, "curl"))
      _out, err, code = run_shell(script, env: { "PATH" => bin })
      assert_equal PrivateHttpAppTool::NO_TOOLS, code
      assert_match(/curl is not installed/, err)
    end
  end

  test "executed: without tr (or any needed tool), curl never runs" do
    script = script_for("path" => "/x")
    in_a_sandbox do |dir|
      _out, err, code = run_shell(script, env: { "PATH" => fake_bin(dir, without: %w[tr]) })
      assert_equal PrivateHttpAppTool::NO_TOOLS, code
      assert_match(/tr is not installed/, err)
      refute File.exist?("#{dir}/curl-args")
    end
  end

  test "executed: a container that is not this app's (by service label) is never called" do
    script = script_for("method" => "POST", "path" => "/x", "body" => { "a" => 1 })
    in_a_sandbox do |dir|
      # Same port, but the running container belongs to another resource key.
      _out, _err, code = run_shell(script, env: { "PATH" => fake_bin(dir, service: "app-999999") })
      assert_equal PrivateHttpAppTool::NOT_THIS_APP, code
      refute File.exist?("#{dir}/curl-args")
    end
  end

  test "executed: docker that cannot be asked is not reported as a missing container" do
    script = script_for("method" => "POST", "path" => "/x", "body" => { "a" => 1 })
    in_a_sandbox do |dir|
      _out, err, code = run_shell(script, env: { "PATH" => fake_bin(dir, docker_fails: true) })
      assert_equal PrivateHttpAppTool::INSPECT_FAILED, code
      assert_match(/could not be inspected/, err)
      refute File.exist?("#{dir}/curl-args")
    end
  end

  test "executed: a container from an older infra revision is never called" do
    script = script_for("method" => "POST", "path" => "/x", "body" => { "a" => 1 })
    in_a_sandbox do |dir|
      stale = @script_app.infra_revision.to_i - 1
      _out, err, code = run_shell(script, env: { "PATH" => fake_bin(dir, revision: stale) })
      assert_equal PrivateHttpAppTool::NOT_THIS_APP, code
      assert_match(/infra revision/, err)
      refute File.exist?("#{dir}/curl-args")
    end
  end

  test "within: a late worker that then times out still cleans up" do
    cleaned = Queue.new
    stub_const(PrivateHttpAppTool, :WORKER_GRACE, 0.2) do
      assert_equal :deadline, tool.send(:within, 0.1, on_late: -> { cleaned << :late }) { sleep 5 }
      assert_equal :late, Timeout.timeout(2) { cleaned.pop }
    end
  end

  test "executed: a UDP-only mapping on the port does not count" do
    script = script_for("method" => "POST", "path" => "/x", "body" => { "a" => 1 })
    in_a_sandbox do |dir|
      _out, _err, code = run_shell(script, env: { "PATH" => fake_bin(dir, published: "8080/udp -> 127.0.0.1:9095") })
      assert_equal PrivateHttpAppTool::NOT_THIS_APP, code
      refute File.exist?("#{dir}/curl-args")
    end
  end

  test "executed: curl keeps dot segments as given" do
    script = script_for("path" => "/v1/../submit")
    in_a_sandbox do |dir|
      run_shell(script, env: { "PATH" => fake_bin(dir) })
      assert_includes File.read("#{dir}/curl-args"), "--path-as-is"
    end
  end

  test "executed: if the app's container does not publish the port, curl never runs" do
    script = script_for("method" => "POST", "path" => "/x", "body" => { "a" => 1 })
    in_a_sandbox do |dir|
      _out, err, code = run_shell(script, env: { "PATH" => fake_bin(dir, published: "127.0.0.1:5432") })
      assert_equal PrivateHttpAppTool::NOT_THIS_APP, code
      assert_match(/no running container of app-\d+ \(infra revision \d+\) publishes/, err)
      refute File.exist?("#{dir}/curl-args")
      refute File.exist?(@request_file), "the request file is deleted even when nothing is sent"
    end
  end

  test "executed: a missing request file means curl never runs" do
    script = script_for("method" => "POST", "path" => "/x", "body" => { "a" => 1 })
    File.delete(@request_file)
    in_a_sandbox do |dir|
      _out, err, code = run_shell(script, env: { "PATH" => fake_bin(dir) })
      assert_equal PrivateHttpAppTool::NO_REQUEST_FILE, code
      assert_match(/nothing was sent/, err)
      refute File.exist?("#{dir}/curl-args")
    end
  end

  test "executed: a response that cannot be read is flagged, not reported empty" do
    script = script_for("path" => "/x")
    in_a_sandbox do |dir|
      bin = fake_bin(dir, write: "printf data", without: %w[head])
      File.write(File.join(bin, "head"), "#!/bin/sh\nexit 1\n") # present, but the read fails
      File.chmod(0o755, File.join(bin, "head"))
      out, = run_shell(script, env: { "PATH" => bin })
      assert_equal "1", out.split("\n#{PrivateHttpAppTool::STATUS_MARKER}").last.split[3]
    end
  end

  test "timeout is capped below the proxy budget" do
    assert_includes script_for("path" => "/", "timeout" => 500), "-m 15 "
    assert_includes script_for("path" => "/"), "-m 12 "
  end

  test "is operator-level and not read-only" do
    assert_nil ToolAuthorization.capability_for("conductor_app", "private_http", {})
    refute ToolAuthorization.read_only?("conductor_app", "private_http")
  end
end
