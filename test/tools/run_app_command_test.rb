require "test_helper"

# conductor_app action=runner with `command`: any program, in any docker or kamal app.
class RunAppCommandTest < ActiveSupport::TestCase
  setup do
    @org = Organization.create!(name: "Acme")
    @users = %i[owner editor member].index_with { |role| User.create!(email: "#{role}@example.com").tap { |u| @org.add_member(u, role: role) } }
    @app = make_app(@org, "shop")
    Current.organization = @org
    Current.read_only = false
  end

  teardown do
    Current.organization = nil
    Current.read_only = false
  end

  def make_app(org, name, slug: name, method: "docker")
    key = SshKey.create!(name: "k-#{slug}", private_key: valid_private_key, organization: org)
    server = org.servers.create!(name: "s-#{slug}", status: "online", ip_address: "10.0.0.#{org.id % 200 + 1}", ssh_key: key)
    org.apps.create!(name: name, slug: slug, server: server, deploy_method: method, repository_url: "https://example.com/r.git")
  end

  def result(**over)
    RemoteAppCommand::Result.new(**{ status: :succeeded, output: "done\n", exit_code: 0, container: "aaa", truncated: false }.merge(over))
  end

  # Stands in for the server: answers `result`, and notes what it was asked to run.
  def with_server(answer = result)
    ran = []
    double = Object.new
    double.define_singleton_method(:run) { |argv, **opts| ran << [ argv, opts ]; answer.respond_to?(:call) ? answer.call : answer }
    RemoteAppCommand.stub(:new, ->(*, **) { double }) { yield ran }
  end

  def call(as: :owner, **input)
    user = as.is_a?(Symbol) ? @users.fetch(as) : as
    ToolRegistry.call("conductor_app", { "action" => "runner", "app_id" => @app.id }.merge(input.stringify_keys), user: user)
  end

  test "an owner runs a program that is not Rails" do
    with_server do |ran|
      res = call(command: [ "node", "reindex.js", "--all" ])

      assert res.success?, res.error
      assert_equal [ "node", "reindex.js", "--all" ], ran.first.first
      assert res.value[:ok]
      assert_equal "done\n", res.value[:output]
      assert_equal 0, res.value[:exit_code]
    end
  end

  test "waits no longer than the Rails runner does" do
    with_server do |ran|
      call(command: [ "true" ])
      assert_equal RunAppRunnerTool::DEADLINE, ran.first.last[:timeout]
    end
  end

  # ---- who ---------------------------------------------------------------

  test "editors and members are refused, and nothing runs or is recorded" do
    with_server do |ran|
      %i[editor member].each { |role| assert call(as: role, command: [ "true" ]).failure?, "#{role} must be refused" }
      assert_empty ran
      assert_equal 0, AppCommandRun.count
    end
  end

  test "a read-only task next to a command does not open the command to an editor" do
    with_server do |ran|
      [ [ "true" ], [], false, "", "true" ].each do |command|
        res = call(as: :editor, task: "db:version", command: command)
        assert_match(/owner/i, res.error, "command: #{command.inspect}")
      end
      assert_empty ran
    end
  end

  test "an owner of a new or suspended organization is refused" do
    with_server do |ran|
      %w[new suspended].each do |level|
        @org.update_columns(trust_level: level)
        assert call(command: [ "true" ]).failure?, "#{level} must be refused"
      end
      assert_empty ran
    end
  end

  test "an owner cannot reach another organization's app, by id or by name" do
    other = make_app(Organization.create!(name: "Other"), "secret-shop")

    with_server do |ran|
      assert_match(/not found/i, call(app_id: other.id, command: [ "true" ]).error)
      assert_match(/not found/i, call(app_id: nil, app_name: "secret-shop", command: [ "true" ]).error)
      assert_empty ran
    end
  end

  test "a platform admin's token stays inside the organization it is for" do
    other = make_app(Organization.create!(name: "Other"), "secret-shop")
    Current.org_scoped = true

    with_server do |ran|
      assert_match(/not found/i, call(as: User.create!(email: "admin@example.com", admin: true), app_id: other.id, command: [ "true" ]).error)
      assert_empty ran
    end
  ensure
    Current.org_scoped = nil
  end

  test "a name that two apps have is refused, not guessed" do
    make_app(@org, "shop", slug: "shop-2")

    with_server do |ran|
      assert_match(/app_id/, call(app_id: nil, app_name: "shop", command: [ "true" ]).error)
      assert_empty ran
    end
  end

  test "a list of names or ids is refused: it would find whichever app comes first" do
    other = make_app(@org, "billing")

    with_server do |ran|
      [ [ "shop" ], [ "shop", "billing" ], { "a" => "shop" } ].each do |name|
        assert call(app_id: nil, app_name: name, command: [ "true" ]).failure?, "must refuse app_name #{name.inspect}"
      end
      [ [ @app.id, other.id ], [ @app.id ], "#{@app.id},#{other.id}" ].each do |id|
        assert call(app_id: id, command: [ "true" ]).failure?, "must refuse app_id #{id.inspect}"
      end
      assert_empty ran
    end
  end

  test "a name that only one app has is enough" do
    with_server do |ran|
      assert call(app_id: nil, app_name: "shop", command: [ "true" ]).success?
      assert_equal 1, ran.size
    end
  end

  test "a token that may only read is refused" do
    Current.read_only = true

    with_server do |ran|
      assert call(command: [ "true" ]).failure?
      assert_empty ran
    end
  end

  # ---- what --------------------------------------------------------------

  test "anything but one list of texts is refused before the server is asked" do
    bad = [ "ls -la", [], [ "" ], [ "  " ], [ "echo", 1 ], [ "echo", nil ], [ "echo", [ "x" ] ], { "a" => "b" }, "", false,
            [ "echo", "a" * 9_000, "b" * 9_000 ], [ "é" * 10_000 ], [ "echo", "a\0b" ], [ "x" ] * (AppCommandRun::MAX_PARTS + 1), [ "x" * (AppCommandRun::MAX_BYTES + 1) ], [ "echo", "\xFF" ] ]

    with_server do |ran|
      bad.each { |command| assert call(command: command).failure?, "must refuse #{command.inspect.first(40)}" }
      assert_empty ran
      assert_equal 0, AppCommandRun.count
    end
  end

  test "a command together with ruby or a task is refused" do
    with_server do |ran|
      assert call(command: [ "true" ], ruby: "puts 1").failure?
      assert call(command: [ "true" ], task: "db:version").failure?
      assert_empty ran
    end
  end

  test "a command of exactly the largest size is accepted" do
    assert_nil AppCommandRun.refusal([ "x" ] * AppCommandRun::MAX_PARTS)
    assert_nil AppCommandRun.refusal([ "x" * AppCommandRun::MAX_BYTES ])
  end

  test "a kamal app is accepted, an app without a server is not" do
    with_server do |ran|
      assert call(app_id: make_app(@org, "kshop", method: "kamal").id, command: [ "true" ]).success?
      homeless = @org.apps.create!(name: "nosrv", slug: "nosrv", deploy_method: "docker", repository_url: "https://example.com/r.git")
      assert_match(/no server/i, call(app_id: homeless.id, command: [ "true" ]).error)
      assert_equal [ 1, 1 ], [ ran.size, AppCommandRun.count ]
    end
  end

  # Some MCP clients send every field of the tool, the unused ones as null.
  test "a command of null is no command: Rails runs work as before" do
    runner = Object.new
    answer = RemoteRailsRunner::Result.new(ok: true, output: "ok", exit_code: 0)
    runner.define_singleton_method(:run) { |*, **| answer }
    runner.define_singleton_method(:run_task) { |*, **| answer }

    RemoteRailsRunner.stub(:new, runner) do
      assert call(ruby: "puts 1", command: nil).success?
      assert call(as: :editor, task: "db:version", command: nil).success?
    end
    assert_equal 0, AppCommandRun.count
  end

  test "a native app is refused" do
    @app = make_app(@org, "native-shop", method: "native")
    with_server { assert_match(/kamal or docker/i, call(command: [ "true" ]).error) }
  end

  # ---- the record --------------------------------------------------------

  test "records who ran what, where, and how it ended" do
    with_server(result(status: :failed, exit_code: 3)) { call(command: [ "node", "a.js" ]) }

    run = AppCommandRun.sole
    assert_equal [ @org, @app, @app.server, @users[:owner] ], [ run.organization, run.app, run.server, run.user ]
    assert_equal [ "node", "a.js" ], run.command
    assert_equal [ "failed", 3 ], [ run.status, run.exit_code ]
    assert run.finished_at
  end

  test "the record is there before the command starts" do
    at_start = nil
    with_server(-> { at_start = AppCommandRun.pluck(:status); result }) { call(command: [ "true" ]) }

    assert_equal [ "running" ], at_start
  end

  test "nothing runs when the record cannot be saved" do
    with_server do |ran|
      AppCommandRun.stub(:create!, ->(*) { raise ActiveRecord::RecordInvalid }) { assert call(command: [ "true" ]).failure? }
      assert_empty ran
    end
  end

  test "a crash in Conductor does not leave the record saying the command still runs" do
    with_server(-> { raise "boom" }) { assert call(command: [ "true" ]).failure? }

    assert_equal "unknown", AppCommandRun.sole.status
  end

  test "a result that cannot be saved still says that the command may have run" do
    create = AppCommandRun.method(:create!)

    # The command crashes or ends well; the database is away for a moment or for longer.
    [ -> { raise "boom" }, -> { result } ].product([ %i[update!], %i[update! update_columns] ]).each do |ending, broken|
      unsaved = lambda do |**attributes|
        create.call(**attributes).tap { |record| broken.each { |name| record.define_singleton_method(name) { |*, **| raise ActiveRecord::ConnectionNotEstablished } } }
      end
      res = with_server(ending) { AppCommandRun.stub(:create!, unsaved) { call(command: [ "true" ]) } }

      assert res.failure?
      assert_match(/may have run/, res.error)
      assert_equal broken.one? ? "unknown" : "running", AppCommandRun.order(:id).last.status
    end
  end

  test "a secret in the message of a crash is hidden" do
    @app.env_variables.create!(key: "API_TOKEN", value: "stored-secret-1", secret: true)

    with_server(-> { raise "cannot use stored-secret-1" }) do
      res = call(command: [ "true" ])
      assert_match(/cannot use \[HIDDEN\]/, res.error)
    end
  end

  test "a stored secret typed as several arguments is not put together again in the record" do
    @app.env_variables.create!(key: "PASSPHRASE", value: "correct horse", secret: true)

    with_server do |ran|
      res = call(command: [ "unlock", "correct", "horse" ])
      assert_equal [ "unlock", "correct", "horse" ], ran.first.first
      refute_match(/correct|horse/, [ AppCommandRun.sole.command_line, res.value[:ran] ].join)
    end
  end

  test "the record outlives the app" do
    with_server { call(command: [ "true" ]) }
    @app.destroy!

    run = AppCommandRun.sole
    assert_nil run.app
    assert_equal "shop", run.app_name
  end

  test "a stored secret typed into the command reaches the program but no record" do
    @app.env_variables.create!(key: "API_TOKEN", value: "stored-secret-1", secret: true)
    argv = [ "curl", "-H", "x-key: stored-secret-1" ]

    with_server do |ran|
      res = call(command: argv)
      assert_equal argv, ran.first.first
      assert_equal [ "curl", "-H", "x-key: [HIDDEN]" ], AppCommandRun.sole.command
      refute_includes res.value.except(:_organization).to_json, "stored-secret-1"
    end
  end

  # With the real RemoteAppCommand: the app's own container is asked, and its secrets are hidden.
  test "a stored secret that the command prints is hidden in the answer" do
    @app.env_variables.create!(key: "API_TOKEN", value: "stored-secret-1", secret: true)
    listed = "#{RemoteAppCommand::LISTED}\n#{[ "a" * 64, @app.resource_key, "web", @app.infra_revision.to_s, "" ].to_json}\n#{RemoteAppCommand::LIST_ENDED}\n"
    replies = [ listed, "#{RemoteAppCommand::STARTED}#{Base64.encode64("token: stored-secret-1\n")}" ]
    ssh, asked = Object.new, nil
    ssh.define_singleton_method(:execute_with_status) { |*, **| { success: true, exit_code: 0, stdout: replies.shift, stderr: "" } }

    SshConnection.stub(:new, ->(server) { asked = server; ssh }) do
      assert_equal "token: [HIDDEN]\n", call(command: [ "printenv", "API_TOKEN" ]).value[:output]
      assert_equal @app.server, asked
    end
  end

  test "the MCP call log keeps neither the command nor its output, and points to the record" do
    input = { action: "runner", app_id: @app.id, command: [ "echo", "typed-by-hand" ] }
    with_server(result(output: "private output")) do
      log = McpCall.record(tool_name: "conductor_app", arguments: input, result: call(command: input[:command]), duration_ms: 1)

      refute_match(/typed-by-hand|private output/, [ log.arguments.to_json, log.result ].join)
      assert_equal AppCommandRun.sole.id, JSON.parse(log.result)["command_run_id"]
    end
  end

  test "a chat keeps the call it made without the command" do
    kept = McpCall.auditable_arguments("conductor_app", { "action" => "runner", "command" => [ "echo", "typed-by-hand" ] })

    refute_includes kept.to_json, "typed-by-hand"
  end

  test "the MCP call log keeps Rails runs as it did" do
    log = McpCall.record(tool_name: "conductor_app", arguments: { "action" => "runner", "ruby" => "puts 1" },
                         result: Result.ok({ output: "1\n" }), duration_ms: 1)

    assert_equal "puts 1", log.arguments["ruby"]
    assert_equal "1\n", JSON.parse(log.result)["output"]
  end

  # ---- what the caller is told -------------------------------------------

  test "every way a run can end is a result that says what happened" do
    { no_container: :no_container, ambiguous: nil, timed_out: :timed_out, not_started: nil, unknown: nil }.each do |status, flag|
      with_server(result(status: status, exit_code: nil, output: "", error: "why")) do
        res = call(command: [ "true" ])

        assert res.success?, "the call itself worked; how the command ended is data"
        refute res.value[:ok]
        assert_equal status.to_s, res.value[:status]
        assert res.value[flag], "#{flag} must be set" if flag
        assert_includes res.value[:message], "why" unless flag
        assert_equal status.to_s, AppCommandRun.order(:id).last.status
      end
    end
  end

  test "a missing container is explained with the labels that were looked for" do
    kamal = make_app(@org, "my-kshop", method: "kamal")

    with_server(result(status: :no_container, exit_code: nil, output: "")) do
      assert_includes call(command: [ "true" ]).value[:message], "service=#{@app.resource_key}"
      message = call(app_id: kamal.id, command: [ "true" ]).value[:message]
      assert_includes message, "service=my-kshop"
      refute_includes message, kamal.resource_key
      kamal.update_columns(self_describing: false)
      assert_includes call(app_id: kamal.id, command: [ "true" ]).value[:message], "service=my-kshop or service=mykshop"
    end
  end

  test "a failed command and a cut output are both reported" do
    with_server(result(status: :failed, exit_code: 127, truncated: true)) do
      res = call(command: [ "nope" ])

      assert_equal [ false, 127, true ], res.value.values_at(:ok, :exit_code, :truncated)
      assert_includes res.value[:message], "127"
    end
  end

  # ---- how a record reads ------------------------------------------------

  test "a run that lost its Conductor process does not read as running for ever" do
    reads = ->(**attributes) { AppCommandRun.new(**attributes).outcome }

    assert_equal "running", reads.(status: "running", created_at: 1.minute.ago)
    assert_equal "result unknown", reads.(status: "running", created_at: 11.minutes.ago)
    assert_equal "ended with exit 127", reads.(status: "failed", exit_code: 127, created_at: 1.minute.ago)
  end

  test "the parts of a command can be told apart when it is shown" do
    assert_equal 'sh -c "echo \"a b\"" ""', AppCommandRun.new(command: [ "sh", "-c", 'echo "a b"', "" ]).command_line
  end
end
