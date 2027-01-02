require "test_helper"

# The shell is run for real, against a `docker` that stands in for the server's. What
# matters is what reaches the program and what comes back, not how the line looks.
class RemoteAppCommandTest < ActiveSupport::TestCase
  # Runs what it is given in /bin/sh, as sshd does, with the sandbox's docker first in PATH.
  class LocalSsh
    attr_reader :commands, :timeouts

    def initialize(test, dir)
      @test, @dir, @commands, @timeouts = test, dir, [], []
    end

    def execute_with_status(command, timeout: nil)
      @commands << command
      @timeouts << timeout
      out, err, code = @test.run_shell(command, env: { "PATH" => "#{@dir}:#{ENV['PATH']}", "SANDBOX" => @dir })
      { success: code.zero?, exit_code: code, stdout: out, stderr: err }
    end
  end

  DOCKER = <<~'SH'.freeze
    #!/bin/sh
    case "$1" in
      ps) printf '%s\n' "$@" > "$SANDBOX/asked"; cat "$SANDBOX/containers" ;;
      exec) shift; printf '%s' "$1" > "$SANDBOX/ran_in"; shift; exec "$@" ;;
    esac
  SH

  setup do
    @org = Organization.create!(name: "Acme")
    @server = @org.servers.create!(name: "s", status: "online", ip_address: "10.0.0.1",
                                   ssh_key: SshKey.create!(name: "k", private_key: valid_private_key, organization: @org))
    @app = make_app("shop", "docker")
  end

  def make_app(name, method)
    @org.apps.create!(name: name, slug: name, server: @server, deploy_method: method, repository_url: "https://example.com/r.git")
  end

  # A kamal app from before Conductor wrote the Kamal config: its repository names the service.
  def make_older_kamal_app(name) = make_app(name, "kamal").tap { |app| app.update_columns(self_describing: false) }

  # One line of `docker ps`, as the command asks for it. Ids are 64 hex digits.
  def container(name, service:, role: "web", revision: nil, destination: nil)
    [ id_of(name), service, role, revision, destination ].map(&:to_s).to_json
  end

  def id_of(name) = Digest::SHA256.hexdigest(name)

  def run_in(containers, argv, app: @app, mask: AppSecretMask.new([]), script: DOCKER)
    in_a_sandbox(files: { "docker" => script, "containers" => Array(containers).map { |line| "#{line}\n" }.join }) do |dir|
      File.chmod(0o755, "#{dir}/docker")
      @ssh = LocalSsh.new(self, dir)
      result = RemoteAppCommand.new(app, ssh: @ssh, mask: mask).run(argv, timeout: 100)
      @asked = File.read("#{dir}/asked").lines.map(&:chomp) if File.exist?("#{dir}/asked")
      @ran_in = File.read("#{dir}/ran_in") if File.exist?("#{dir}/ran_in")
      result
    end
  end

  def live = container("aaa", service: @app.resource_key, revision: @app.infra_revision)

  test "runs a program that has nothing to do with Rails and returns its output and exit code" do
    result = run_in(live, [ "sh", "-c", "echo out; echo err >&2; exit 7" ])

    assert_equal :failed, result.status
    assert_equal 7, result.exit_code
    assert_equal [ "err", "out" ], result.output.lines.map(&:chomp).sort
    assert_equal id_of("aaa"), @ran_in
  end

  test "a program that ends well is a success" do
    result = run_in(live, [ "true" ])

    assert_equal :succeeded, result.status
    assert_equal 0, result.exit_code
    assert_equal "", result.output
  end

  test "every argument arrives as it was given, and none of it runs on the server" do
    args = [ "a b", "", "$(touch pwned)", "`id`", "; echo no", "it's", "two\nlines", "--flag=*", "\\", "é" ]
    result = run_in(live, [ "printf", "<%s>", *args ])

    assert_equal args.map { |arg| "<#{arg}>" }.join, result.output
  end

  test "sends back the first part of a long output and says that it was cut" do
    result = run_in(live, [ "sh", "-c", "head -c 200000 /dev/zero | tr '\\0' x && exit 5" ])

    assert_equal RemoteAppCommand::MAX_OUTPUT, result.output.bytesize
    assert result.truncated
    assert_equal 5, result.exit_code, "a cut must not hide how the command ended"
  end

  test "output of exactly the limit is not called cut" do
    result = run_in(live, [ "sh", "-c", "head -c #{RemoteAppCommand::MAX_OUTPUT} /dev/zero | tr '\\0' x" ])

    refute result.truncated
  end

  # The cut and the hiding, together: wherever the cut falls in a secret, no piece of it shows.
  test "a secret split by the cut leaves no part of itself visible" do
    secret = "QZJKWVYPLMNB"
    mask = AppSecretMask.new([ secret ])

    (0..secret.length).each do |before_cut|
      filler = RemoteAppCommand::MAX_OUTPUT - before_cut
      result = run_in(live, [ "sh", "-c", "head -c #{filler} /dev/zero | tr '\\0' .; printf #{secret}; echo more" ], mask: mask)

      assert result.truncated
      assert_empty result.output.scan(/[#{secret}]/) - AppSecretMask::HIDDEN.chars,
                   "part of the secret is visible with #{before_cut} characters before the cut"
      assert_equal before_cut.positive?, result.output.end_with?(AppSecretMask::HIDDEN)
    end
  end

  test "binary output comes back as valid text" do
    result = run_in(live, [ "printf", '\\377ok' ])

    assert result.output.valid_encoding?
    assert_match(/ok\z/, result.output)
  end

  test "a login banner is not taken for the command's output" do
    ssh = Object.new
    decoy = container("decoy", service: @app.resource_key)
    replies = [ "Welcome!\n#{decoy}\n#{RemoteAppCommand::LISTED}\n#{live}\n#{RemoteAppCommand::LIST_ENDED}\n", "Welcome!\n#{RemoteAppCommand::STARTED}#{Base64.encode64('hello')}#{RemoteAppCommand::ENDED}" ]
    ssh.define_singleton_method(:execute_with_status) { |*, **| { success: true, exit_code: 0, stdout: replies.shift, stderr: "" } }

    result = RemoteAppCommand.new(@app, ssh: ssh, mask: AppSecretMask.new([])).run([ "true" ], timeout: 100)

    assert_equal [ "hello", id_of("aaa") ], [ result.output, result.container ]
  end

  # ---- which container ---------------------------------------------------

  test "the web container is used when the app has several" do
    run_in([ container("job", service: @app.resource_key, role: "worker"), container("web", service: @app.resource_key) ], [ "true" ])

    assert_equal id_of("web"), @ran_in
  end

  test "the newest web container is used while two releases overlap" do
    run_in([ container("new", service: @app.resource_key), container("old", service: @app.resource_key) ], [ "true" ])

    assert_equal id_of("new"), @ran_in
  end

  test "a Compose service with the app's label is found" do
    run_in(container("compose", service: @app.resource_key, role: "web", revision: nil), [ "true" ])

    assert_equal id_of("compose"), @ran_in
  end

  test "a container that says no role, or only another one, is used when there is no web one" do
    [ "", "worker" ].each do |role|
      run_in(container("only", service: @app.resource_key, role: role), [ "true" ])
      assert_equal id_of("only"), @ran_in
    end
  end

  test "refuses to choose between several roles when none of them is web" do
    result = run_in([ container("j", service: @app.resource_key, role: "jobs"), container("f", service: @app.resource_key, role: "frontend") ], [ "true" ])

    assert_equal :ambiguous, result.status
    assert_nil @ran_in
  end

  # The stand-in answers whatever it is asked, so what it is asked is checked here.
  test "asks Docker for running containers only, with whole ids, in the order the answer is read" do
    run_in(live, [ "true" ])

    labels = %w[service role conductor.infra_revision destination].map { |label| %({{json (.Label "#{label}")}}) }
    assert_equal [ "ps", "--no-trunc", "--format", "[#{[ '{{json .ID}}', *labels ].join(',')}]" ], @asked
  end

  test "nothing runs when the app has no running container" do
    others = [ container("x", service: "other"), container("y", service: "#{@app.resource_key}0"), container("z", service: "") ]
    result = run_in(others, [ "true" ])

    assert_equal :no_container, result.status
    assert_nil @ran_in
  end

  test "a container from an earlier setup of the app is not used" do
    result = run_in(container("old", service: @app.resource_key, revision: @app.infra_revision + 1), [ "true" ])

    assert_equal :no_container, result.status
    assert_nil @ran_in
  end

  test "a docker app is not looked for under its name, which another container may carry" do
    result = run_in(container("x", service: @app.slug), [ "true" ])

    assert_equal :no_container, result.status
  end

  test "a kamal app is found under its service name" do
    run_in(container("k", service: "my-shop", destination: "production"), [ "true" ], app: make_app("my-shop", "kamal"))
    assert_equal id_of("k"), @ran_in

    run_in(container("older", service: "oldshop"), [ "true" ], app: make_older_kamal_app("old-shop"))
    assert_equal id_of("older"), @ran_in
  end

  test "refuses a container that another app on the server could claim" do
    lookalike = make_app(@app.resource_key, "kamal") # a name that is another app's label
    line = container("aaa", service: @app.resource_key)

    [ @app, lookalike ].each do |app|
      result = run_in(line, [ "true" ], app: app)
      assert_equal :ambiguous, result.status
      assert_nil @ran_in
    end
  end

  test "a container that an app of the same organization left behind when it moved is not used" do
    elsewhere = @org.servers.create!(name: "s2", status: "online", ip_address: "10.0.0.2")
    app = make_older_kamal_app("my-app")
    moved = make_app("myapp", "kamal")
    left_behind = container("old", service: "myapp")

    moved.update_columns(server_id: elsewhere.id)
    assert_equal :ambiguous, run_in(left_behind, [ "true" ], app: app).status
    moved.update_columns(server_id: @server.id, deploy_method: "docker")
    assert_equal :ambiguous, run_in(left_behind, [ "true" ], app: app).status
    assert_nil @ran_in
  end

  test "another app's Kamal accessory is not taken for an app of that name" do
    make_app("shop-two", "kamal")
    app = make_app("shop-two-db", "kamal")
    result = run_in(container("accessory", service: "shop-two-db", role: ""), [ "true" ], app: app)

    assert_equal :no_container, result.status
  end

  # Anyone who builds an image chooses its labels. Docker prints them as they are.
  test "a label cannot pass for another container or for an option of docker" do
    [ id_of("victim"), "--privileged" ].each do |id|
      forged = [ id, @app.resource_key, "web", "", "" ]
      [ "\n#{forged.join('|')}", "\n#{forged.to_json}", "|a|b" ].each do |label|
        run_in([ container("evil", service: "other", destination: label), live ], [ "true" ])
        assert_equal id_of("aaa"), @ran_in, label.inspect
      end
    end
  end

  test "an id that is not one is never given to docker" do
    result = run_in([ "--privileged", @app.resource_key, "web", "", "" ].to_json, [ "true" ])

    assert_equal :not_started, result.status
    assert_nil @ran_in
  end

  test "the same name in another organization is no reason to refuse" do
    other = Organization.create!(name: "Other")
    elsewhere = other.servers.create!(name: "s2", status: "online", ip_address: "10.0.0.2")
    make_app(@app.resource_key, "kamal").update_columns(server_id: elsewhere.id, organization_id: other.id)
    run_in(live, [ "true" ])

    assert_equal id_of("aaa"), @ran_in
  end

  test "a kamal app's own service name wins over the one without separators" do
    app = make_older_kamal_app("my-store")
    both = [ container("stripped", service: "mystore"), container("own", service: "my-store") ]

    [ both, both.reverse ].each do |running|
      run_in(running, [ "true" ], app: app)
      assert_equal id_of("own"), @ran_in
    end
  end

  test "an older kamal app is found by the service name its last deploy reported, and by no other" do
    app = make_older_kamal_app("my-store")
    app.update_columns(kamal_service_name: "storefront")

    run_in(container("real", service: "storefront"), [ "true" ], app: app)
    assert_equal id_of("real"), @ran_in
    %w[my-store mystore].each do |guess|
      assert_equal :no_container, run_in(container("other", service: guess), [ "true" ], app: app).status
    end
  end

  test "a container under the service name that another app reported is not used" do
    make_older_kamal_app("elsewhere").update_columns(kamal_service_name: "store")
    app = make_app("store", "kamal")

    assert_equal :ambiguous, run_in(container("s", service: "store", destination: "production"), [ "true" ], app: app).status
    assert_nil @ran_in
  end

  test "an app that reported its service name no longer claims a guessed one" do
    make_older_kamal_app("my-store").update_columns(kamal_service_name: "storefront")
    app = make_app("mystore", "kamal")
    run_in(container("s", service: "mystore", destination: "production"), [ "true" ], app: app)

    assert_equal id_of("s"), @ran_in
  end

  test "the name without separators does not count when Conductor wrote the app's Kamal config" do
    app = make_app("my-store", "kamal")
    assert app.self_describing?

    assert_equal :no_container, run_in(container("stripped", service: "mystore"), [ "true" ], app: app).status
  end

  test "a kamal app does not use the container it had as a docker app" do
    app = make_app("switched", "kamal")

    assert_equal :no_container, run_in(container("old", service: app.resource_key), [ "true" ], app: app).status
  end

  test "another environment is not used because it is the only one running" do
    # What Conductor deploys: production with a config of its own, no environment with the repository's.
    { make_app("store", "kamal") => "production", make_older_kamal_app("depot") => "" }.each do |app, deployed|
      ([ "", "production", "staging" ] - [ deployed ]).each do |other|
        @ran_in = nil
        assert_equal :ambiguous, run_in(container("o", service: app.slug, destination: other), [ "true" ], app: app).status
        assert_nil @ran_in
      end
      run_in(container(app.slug, service: app.slug, destination: deployed), [ "true" ], app: app)
      assert_equal id_of(app.slug), @ran_in
    end
  end

  test "the environment label means nothing for an app that Kamal does not deploy" do
    run_in(container("d", service: @app.resource_key, destination: "eu-west"), [ "true" ])

    assert_equal id_of("d"), @ran_in
  end

  test "refuses to choose between two environments of one service" do
    app = make_app("store", "kamal")
    result = run_in([ container("s", service: "store", destination: "staging"), container("p", service: "store", destination: "production") ],
                    [ "true" ], app: app)

    assert_equal :ambiguous, result.status
    assert_nil @ran_in
  end

  # ---- what can go wrong -------------------------------------------------

  def scripted(*replies, secrets: [])
    ssh = Object.new
    ssh.define_singleton_method(:execute_with_status) { |*, **| replies.shift }
    RemoteAppCommand.new(@app, ssh: ssh, mask: AppSecretMask.new(secrets)).run([ "true" ], timeout: 100)
  end

  def listed = { success: true, exit_code: 0, stdout: "#{RemoteAppCommand::LISTED}\n#{live}\n#{RemoteAppCommand::LIST_ENDED}\n", stderr: "" }

  test "a server that cannot be reached means nothing ran" do
    result = scripted({ success: false, exit_code: 1, stdout: "", stderr: "", error: "Connection refused: no" })

    assert_equal :not_started, result.status
    assert_match(/Connection refused/, result.error)
  end

  test "a session that did not open in time for the command means nothing ran" do
    result = scripted(listed, { success: false, exit_code: 1, stdout: "", stderr: "",
                                error: "Connection timed out: no SSH session in time — the command was not started" })

    assert_equal :not_started, result.status
  end

  test "an answer without the list is not read as one" do
    result = scripted({ success: true, exit_code: 0, stdout: "#{live}\n", stderr: "" })

    assert_equal :not_started, result.status
  end

  test "a list that did not arrive whole is not chosen from" do
    whole = listed[:stdout]
    row_end = whole.index(RemoteAppCommand::LIST_ENDED)

    [ whole.index("\n") + 1, whole.index("\n") + 20, row_end, row_end + 5 ].each do |length|
      assert_equal :not_started, scripted(listed.merge(stdout: whole.first(length))).status, "cut after #{length}"
    end
  end

  test "nothing runs when the app moved or changed form during the lookup" do
    changes = [ { infra_revision: @app.infra_revision + 1 }, { deploy_method: "kamal" }, { server_id: nil }, { slug: "renamed" }, { self_describing: true }, { kamal_service_name: "other" } ]
    changes.each do |change|
      before = App.where(id: @app.id).pick(*change.keys)
      ssh, app, reply, asked = Object.new, @app, listed, 0
      ssh.define_singleton_method(:execute_with_status) { |*, **| asked += 1; App.where(id: app.id).update_all(change); reply }

      assert_equal :not_started, RemoteAppCommand.new(@app, ssh: ssh, mask: AppSecretMask.new([])).run([ "true" ], timeout: 100).status
      assert_equal 1, asked, change.inspect
      App.where(id: @app.id).update_all(change.keys.first => before)
    end
  end

  test "an error that was cut in the middle of a secret hides the piece that arrived" do
    cut = { success: false, stdout: "", stderr: "refused for stored-sec" }

    [ { exit_code: nil, timed_out: true }, { exit_code: 1 } ].each do |ending|
      assert_equal "refused for [HIDDEN]", scripted(cut.merge(ending), secrets: [ "stored-secret" ]).error
    end
  end

  test "a secret in an error is hidden" do
    refused = { success: false, exit_code: 1, stdout: "", stderr: "", error: "no entry for stored-secret" }
    lost = { success: false, exit_code: 1, stdout: "", stderr: "bad stored-secret" }

    assert_equal "no entry for [HIDDEN]", scripted(refused, secrets: [ "stored-secret" ]).error
    assert_equal "bad [HIDDEN]", scripted(listed, lost, secrets: [ "stored-secret" ]).error
  end

  test "the time that finding the container took is taken from the command's" do
    { [ 100, 15 ] => [ 20, 85 ], [ 5, 0 ] => [ 5, 5 ], [ 100, 100 ] => [ 20 ], [ 100, 120 ] => [ 20 ] }.each do |(limit, lookup), expected|
      timeouts, replies, clock = [], [ listed, { success: true, exit_code: 0, stdout: RemoteAppCommand::STARTED, stderr: "" } ], [ 0, lookup ]
      ssh = Object.new
      ssh.define_singleton_method(:execute_with_status) { |*, timeout:| timeouts << timeout; replies.shift }
      command = RemoteAppCommand.new(@app, ssh: ssh, mask: AppSecretMask.new([]))
      command.stub(:monotonic_now, -> { clock.shift }) { command.run([ "true" ], timeout: limit) }
        .then { |result| assert_equal expected.one?, result.status == :not_started }

      assert_equal expected, timeouts
    end
  end

  test "a slow check of the app counts towards the time limit" do
    clock, asked, reply = 0, 0, listed
    ssh = Object.new
    ssh.define_singleton_method(:execute_with_status) { |*, **| asked += 1; reply }
    command = RemoteAppCommand.new(@app, ssh: ssh, mask: AppSecretMask.new([]))
    result = command.stub(:monotonic_now, -> { clock }) do
      command.stub(:changed?, -> { clock = 101; false }) { command.run([ "true" ], timeout: 100) }
    end

    assert_equal [ :not_started, 1 ], [ result.status, asked ]
  end

  test "a server without docker means nothing ran" do
    result = run_in(live, [ "true" ], script: "#!/bin/sh\necho 'docker is broken' >&2; exit 1\n")

    assert_equal :not_started, result.status
    assert_match(/docker is broken/, result.error)
  end

  test "the deadline keeps the output so far and covers both steps" do
    result = scripted(listed, { success: false, exit_code: nil, timed_out: true, stderr: "",
                                stdout: "#{RemoteAppCommand::STARTED}#{Base64.encode64('first part')}" })

    assert_equal :timed_out, result.status
    assert_equal "first part", result.output

    run_in(live, [ "true" ])
    assert_operator @ssh.timeouts.first, :<=, RemoteAppCommand::LOOKUP_BUDGET
    assert_operator @ssh.timeouts.last, :<=, 100
  end

  test "output that stopped in the middle of a secret hides the piece that arrived" do
    lost = { success: false, exit_code: nil, stderr: "", stdout: "#{RemoteAppCommand::STARTED}#{Base64.encode64('key: stored-sec')}" }

    # The last one: the exit status came, the rest of the output did not.
    [ lost.merge(timed_out: true), lost.merge(error: "SSH error: closed"), lost.merge(success: true, exit_code: 0) ].each do |reply|
      result = scripted(listed, reply, secrets: [ "stored-secret" ])
      assert_equal "key: [HIDDEN]", result.output
      assert result.truncated
    end
  end

  test "a closing marker that did not arrive whole adds nothing to the output" do
    sent = "#{RemoteAppCommand::STARTED}#{Base64.encode64('key: stored-sec')}"

    (0...RemoteAppCommand::ENDED.length).each do |arrived|
      result = scripted(listed, { success: false, exit_code: nil, timed_out: true, stderr: "", stdout: sent + RemoteAppCommand::ENDED.first(arrived) },
                        secrets: [ "stored-secret" ])
      assert_equal [ "key: [HIDDEN]", true ], [ result.output, result.truncated ], "with #{arrived} characters of the marker"
    end
  end

  test "a server's own words do not make a command that started one that did not" do
    result = scripted(listed, { success: false, exit_code: 1, stdout: "", stderr: "", error: "SSH error: the command was not started" })

    assert_equal :unknown, result.status
  end

  test "a connection lost after the command was sent is not reported as not started" do
    result = scripted(listed, { success: false, exit_code: 1, stdout: "", stderr: "", error: "SSH error: closed by remote host" })

    assert_equal :unknown, result.status
  end

  test "an answer without the start marker is unknown, whatever it says it ended with" do
    [ 0, 1, 92 ].each do |code|
      result = scripted(listed, { success: code.zero?, exit_code: code, stdout: "", stderr: "" })
      assert_equal [ :unknown, true ], [ result.status, result.truncated ]
    end
  end

  test "a missing exit status is unknown, not a success" do
    result = scripted(listed, { success: false, exit_code: nil, stdout: RemoteAppCommand::STARTED, stderr: "", error: "ended without an exit status" })

    assert_equal :unknown, result.status
  end

  test "a server without the tools to send output safely runs nothing" do
    %w[head cat base64].each do |missing|
      in_a_sandbox(files: { "docker" => "#!/bin/sh\n: > \"$SANDBOX/ran\"\n" }) do |dir|
        File.chmod(0o755, "#{dir}/docker")
        (%w[head cat base64] - [ missing ]).each { |tool| File.symlink(`command -v #{tool}`.chomp, "#{dir}/#{tool}") }
        ssh, replies, test = Object.new, [ listed ], self
        ssh.define_singleton_method(:execute_with_status) do |command, **|
          next replies.shift if replies.any?

          out, err, code = test.run_shell(command, env: { "PATH" => dir, "SANDBOX" => dir })
          { success: code.zero?, exit_code: code, stdout: out, stderr: err }
        end
        result = RemoteAppCommand.new(@app, ssh: ssh, mask: AppSecretMask.new([])).run([ "true" ], timeout: 100)

        assert_equal [ :not_started, "#{missing} is not installed on the server" ], [ result.status, result.error ]
        refute File.exist?("#{dir}/ran")
      end
    end
  end
end
