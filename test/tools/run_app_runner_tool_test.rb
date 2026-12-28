require "test_helper"

class RunAppRunnerToolTest < ActiveSupport::TestCase
  setup do
    @org = Organization.create_for(User.create!(email: "runner@example.com"), name: "Acme")
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "s", status: "online", ip_address: "10.0.0.1", ssh_key: key)
  end

  def make_app(method: "kamal")
    @org.apps.create!(name: "web-#{method}", slug: "web-#{method}", server: @server,
                      deploy_method: method, repository_url: "https://example.com/r.git")
  end

  def tool = RunAppRunnerTool.new(user: nil)

  # A RemoteRailsRunner double whose run/run_task return a fixed Result.
  def runner_double(output:, exit_code:, ok: true, timed_out: false, calls: [])
    res = RemoteRailsRunner::Result.new(ok: ok, output: output, exit_code: exit_code, timed_out: timed_out)
    Object.new.tap do |o|
      o.define_singleton_method(:run) { |_, **opts| calls << opts; res }
      o.define_singleton_method(:run_task) { |_, **opts| calls << opts; res }
    end
  end

  test "action runner dispatches to RunAppRunnerTool" do
    assert_equal RunAppRunnerTool, ConductorAppTool::ACTIONS["runner"]
  end

  test "unknown app is a clean failure" do
    res = tool.call("app_id" => 0, "ruby" => "puts 1")
    assert res.failure?
    assert_match(/not found/i, res.error)
  end

  test "rejects a native app (no container to exec into)" do
    app = make_app(method: "native")
    res = tool.call("app_id" => app.id, "ruby" => "puts 1")
    assert res.failure?
    assert_match(/kamal or docker/i, res.error)
  end

  test "rejects passing both ruby and task" do
    app = make_app
    res = tool.call("app_id" => app.id, "ruby" => "puts 1", "task" => "db:migrate:status")
    assert res.failure?
    assert_match(/either/i, res.error)
  end

  test "rejects passing neither ruby nor task" do
    app = make_app
    res = tool.call("app_id" => app.id)
    assert res.failure?
  end

  test "rejects a task name with shell metacharacters" do
    app = make_app
    res = tool.call("app_id" => app.id, "task" => "db:migrate; rm -rf /")
    assert res.failure?
    assert_match(/invalid task/i, res.error)
  end

  test "runs ruby in the container and returns the output" do
    app = make_app
    RemoteRailsRunner.stub(:new, ->(*) { runner_double(output: "42\n", exit_code: 0) }) do
      res = tool.call("app_id" => app.id, "ruby" => "puts 6*7")
      assert res.success?, res.error
      assert_equal "ruby", res.value[:kind]
      assert res.value[:ok]
      assert_equal "42\n", res.value[:output]
    end
  end

  test "runs a rake/rails task in the container" do
    app = make_app
    RemoteRailsRunner.stub(:new, ->(*) { runner_double(output: "up\n", exit_code: 0) }) do
      res = tool.call("app_id" => app.id, "task" => "db:migrate:status")
      assert res.success?, res.error
      assert_equal "task", res.value[:kind]
      assert_equal "db:migrate:status", res.value[:ran]
    end
  end

  test "reports no running container distinctly (not a generic success)" do
    app = make_app
    RemoteRailsRunner.stub(:new, ->(*) { runner_double(output: "NO_CONTAINER (service: web-kamal)", exit_code: 3, ok: false) }) do
      res = tool.call("app_id" => app.id, "ruby" => "puts 1")
      assert res.success?, "the tool call itself succeeds — the container state is data"
      assert res.value[:no_container]
      refute res.value[:ok]
      assert_match(/no running container/i, res.value[:message])
    end
  end

  # The 502s reported from the field: a runner call that outlives the HTTP budget
  # is cut by a layer in front of Rails, which then renders an HTML error page
  # instead of a JSON result. The runner must stop waiting BEFORE that budget ends,
  # so the reply is always Conductor's own.
  test "bounds ruby and task runs by a deadline inside the proxy's response budget" do
    app = make_app
    calls = []
    RemoteRailsRunner.stub(:new, ->(*) { runner_double(output: "", exit_code: 0, calls: calls) }) do
      tool.call("app_id" => app.id, "ruby" => "puts 1")
      tool.call("app_id" => app.id, "task" => "db:migrate:status")
    end

    assert_equal [ RunAppRunnerTool::DEADLINE ] * 2, calls.map { |c| c[:timeout] }
    assert_operator RunAppRunnerTool::DEADLINE, :<, DeployContract.proxy_response_timeout
  end

  test "a run that hits the deadline is a JSON result saying so, not a generic failure" do
    app = make_app
    RemoteRailsRunner.stub(:new, ->(*) { runner_double(output: "partial\n", exit_code: nil, ok: false, timed_out: true) }) do
      res = tool.call("app_id" => app.id, "ruby" => "puts 1")

      assert res.success?, "the tool call itself succeeds — the timeout is data"
      assert res.value[:timed_out]
      refute res.value[:ok]
      refute res.value[:no_container]
      assert_equal "partial\n", res.value[:output]
      assert_match(/stopped waiting after #{RunAppRunnerTool::DEADLINE}s/i, res.value[:message])
      assert_match(/may still be running/i, res.value[:message],
        "the script was not killed — saying it failed would invite a blind retry of a mutation")
    end
  end
end
