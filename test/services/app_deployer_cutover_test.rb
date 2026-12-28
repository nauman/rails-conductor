require "test_helper"

# ADR 0003 — candidate → health → swap → drain. These tests are about ORDER:
# a cutover is only zero-downtime if nothing stops the old container until
# traffic is already on a proven new one.
class AppDeployerCutoverTest < ActiveSupport::TestCase
  class FakeSsh
    attr_reader :commands

    def initialize(healthy: true, fail_on: nil)
      @commands = []
      @healthy = healthy
      @fail_on = fail_on
    end

    # Sensitive values travel as FILE CONTENT over scp, never as a command — the
    # whole point, since anything passed through exec becomes a command string on
    # the remote host.
    attr_reader :uploads
    def upload_content(content, path, mode: nil)
      (@uploads ||= []) << [ content, path, mode ]
      true
    end

    def execute_with_status(cmd)
      @commands << cmd
      failed = @fail_on && cmd.include?(@fail_on)
      { success: !failed, exit_code: failed ? 5 : 0, stdout: output_for(cmd), output: @last_output, stderr: failed ? "forced failure" : "" }
    end

    def output = @last_output.to_s

    def execute(cmd)
      execute_with_status(cmd)
      true
    end

    def output_for(cmd)
      @last_output =
        if cmd.include?("label=service=")     then "oldcid999"
        elsif cmd.include?("docker inspect")  then "172.18.0.5 "
        elsif cmd.include?("{{.Ports}}")      then "MAYBE_FREE"
        elsif cmd.include?("curl -sf")        then (@healthy ? "healthy" : "")
        elsif cmd.include?('docker ps -q -f "name=^/app-') then "newcid111"
        elsif cmd.include?("docker ps -q")    then "oldcid999"
        else ""
        end
    end
  end

  setup do
    @org = Organization.create!(name: "Acme")
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.1",
                                   edge_type: "kamal_proxy")
    # NOTE on the fixture: real traffic through AppDeployer is deploy_method
    # "docker" — DeployAppJob sends kamal apps to KamalDeployer. It says "kamal"
    # here because the migration and seed GATES this file also exercises are
    # kamal-only by validation, and the cutover logic under test is
    # method-agnostic. Worth knowing when reading an assertion about dispatch.
    @app = @org.apps.create!(name: "Shop", slug: "shop", server: @server, deploy_method: "kamal",
                             port: 3000, image_name: "shop", domain: "shop.example.com",
                             health_check_path: "/up", repository_url: "https://github.com/x/y.git")
    @deployment = @app.deployments.create!(status: "deploying", commit_sha: "abc1234def")
    @deployer = AppDeployer.new(@app, @deployment)
  end

  # Docker's name filter takes any part of a name. What is found here is stopped later.
  test "a neighbour whose name begins the same is not the container a deploy replaces" do
    neighbour = Class.new(FakeSsh) do
      def output_for(cmd)
        return @last_output = "" if cmd.include?("label=service=")
        return super unless cmd.start_with?("docker ps -q") && (pattern = cmd[/name=([^\s"]+)/, 1]) && !pattern.include?("app-")

        @last_output = "/conductor-shop-admin".match?(pattern) ? "adm1nc1d" : ""
      end
    end.new
    cutover(neighbour)
    assert_empty neighbour.commands.grep(/adm1nc1d/)
    assert_match(/Previous container: \(none\)/, @deployment.reload.log)
  end

  # Drives the cutover steps in order against a recording fake.
  def cutover(ssh)
    @deployer.stub(:ssh, ssh) do
      @deployer.stub(:sleep, nil) do
        # Drive the REAL step list, not a copy of it. A duplicated list lets the
        # production order and the tested order drift apart silently, which is
        # exactly the kind of gap that makes an ordering test worthless.
        (AppDeployer::ZERO_DOWNTIME_STEPS - %i[ensure_docker prepare_repository_access clone_or_pull_repo build_image cleanup])
          .each_with_object({}) do |step, out|
            out[step] = @deployer.send(step)
            break out unless out[step]
          end
      end
    end
  end

  def index_of(ssh, pattern)
    ssh.commands.index { |c| c.match?(pattern) }
  end

  # ADR 0006. A candidate is a thing that has not won yet, so it must not be
  # granted the lifecycle of a thing that has. `unless-stopped` means "come back on
  # daemon start unless a human explicitly stopped you", and nobody stops a deploy
  # that was abandoned halfway — one such candidate returned with every reboot and
  # ran production jobs on stale code for fifteen days.
  test "a candidate is born ephemeral so an abandoned one dies at the next reboot" do
    ssh = FakeSsh.new
    cutover(ssh)

    run_cmd = ssh.commands.find { |c| c.start_with?("docker run -d") }
    assert run_cmd, "expected the candidate to be started"
    assert_includes run_cmd, "--restart no"
    assert_not_includes run_cmd, "--restart unless-stopped"
  end

  # NOTHING SERVING IS EVER EPHEMERAL. Promotion runs before the edge moves, so
  # there is no instant where production carries traffic on `--restart no`. Two
  # earlier orderings — after the drain, then after the edge swap — only narrowed
  # that window; this removes it.
  test "the candidate is promoted before the edge swap, so production is never ephemeral" do
    ssh = FakeSsh.new
    cutover(ssh)

    promote = index_of(ssh, /docker update --restart unless-stopped/)
    assert promote, "expected the candidate to be promoted"
    edge = index_of(ssh, /kamal-proxy|caddy|deploy .*--target/i) || index_of(ssh, /docker stop/)
    assert_operator promote, :<, edge,
                    "promotion must precede anything that moves traffic onto the candidate"
  end

  # A survivor of an earlier attempt can already be serving on `--restart no`.
  # Every step between adopting it and promoting it is a chance for the process to
  # die and leave production unable to come back, so repair it on adoption.
  test "a reused serving candidate has its restart policy repaired immediately" do
    # The reuse branch is only taken when the SERVING container and the container
    # under the candidate's name are the same one — i.e. a previous attempt died
    # after publishing the edge. This fake makes both lookups agree.
    same = Class.new(FakeSsh) do
      def output_for(_cmd) = (@last_output = "samecid777")
    end.new

    @deployer.stub(:ssh, same) { @deployer.stub(:sleep, nil) { @deployer.send(:start_candidate) } }

    assert same.commands.any? { |c| c.match?(/docker ps -q -f "name=/) }, "expected the reuse probe"
    assert same.commands.any? { |c| c.match?(/docker update --restart unless-stopped samecid777/) },
           "a candidate adopted while already serving must not be left ephemeral: #{same.commands.last(3)}"
    assert same.commands.none? { |c| c.start_with?("docker run -d") },
           "the serving container must be reused, not replaced"
  end

  # The record must never point at a container that is about to be removed.
  test "a log line that fails after traffic moved does not remove what is serving" do
    ssh = FakeSsh.new
    log = @deployer.method(:log)
    broken = ->(message) { message.start_with?("Edge published") ? raise("cable is down") : log.call(message) }
    @deployer.stub(:log, broken) { cutover(ssh) }

    moved = ssh.commands.index { |c| c.include?("kamal-proxy deploy") }
    assert moved
    assert_empty ssh.commands[moved..].grep(/docker rm -f \S*(-r\d|newcid)/)
    assert_equal "newcid111", @app.reload.container_id
  end

  test "neither container is removed when nobody knows which one has the traffic" do
    ssh = FakeSsh.new
    unclear = Object.new
    unclear.define_singleton_method(:to) { |_| raise EdgeMove::Unclear, "the edge could not be asked" }
    result = EdgeMove.stub(:new, unclear) { cutover(ssh) }

    assert_equal false, result[:republish_edge_route]
    started = ssh.commands.index { |c| c.start_with?("docker run -d") }
    assert_empty ssh.commands[started..].grep(/docker (rm|stop)/)
    assert_match(/Both containers were left running \(oldcid999 and app-/, @deployment.reload.log)
  end

  test "a failed promotion restores the recorded container to the incumbent" do
    ssh = FakeSsh.new(fail_on: "docker update --restart")
    @app.update_columns(container_id: "newcid111")

    @deployer.stub(:ssh, ssh) do
      @deployer.stub(:sleep, nil) do
        @deployer.instance_variable_set(:@previous_container, "oldcid999")
        @deployer.instance_variable_set(:@candidate_container, "newcid111")
        @deployer.instance_variable_set(:@candidate_name, "app-x")
        @deployer.send(:promote_candidate)
      end
    end

    assert_equal "oldcid999", @app.reload.container_id,
                 "the record must follow the container that is still serving"
  end

  # The outage this nearly caused: in the reuse branch the candidate IS the
  # incumbent, so the container_id guard is skipped — and discarding would then
  # `docker rm -f` the container currently serving the site, to fix a restart policy.
  test "a failed promotion never removes a candidate that is already serving" do
    ssh = FakeSsh.new(fail_on: "docker update --restart")

    ok = @deployer.stub(:ssh, ssh) do
      @deployer.instance_variable_set(:@previous_container, "samecid777")
      @deployer.instance_variable_set(:@candidate_container, "samecid777")
      @deployer.instance_variable_set(:@candidate_name, "app-x")
      @deployer.send(:promote_candidate)
    end

    assert_not ok, "an unpromotable serving container must fail the deploy"
    assert ssh.commands.none? { |c| c.match?(/docker rm -f/) },
           "must NEVER remove the live serving container to fix a restart policy"
  end

  # A failure here costs nothing: the edge has not moved and the incumbent is still
  # serving, so it is an ordinary pre-cutover failure like a failed health check.
  test "a candidate that cannot be promoted is discarded, and traffic never moves" do
    ssh = FakeSsh.new(fail_on: "docker update --restart")

    ok = @deployer.stub(:ssh, ssh) do
      @deployer.stub(:sleep, nil) { @deployer.send(:start_candidate) && @deployer.send(:promote_candidate) }
    end

    assert_not ok, "refusing to move traffic onto a container that would not survive a reboot"
    assert index_of(ssh, /docker rm -f/), "the unpromotable candidate must be discarded"
    assert_nil index_of(ssh, /docker stop/), "the incumbent must keep serving"
  end

  test "a kamal-proxy app with a domain uses the zero-downtime path" do
    assert @deployer.send(:zero_downtime_cutover?)
  end

  test "a caddy app also gets zero-downtime, via a second host port" do
    @app.server.update!(edge_type: "caddy")
    assert @deployer.send(:zero_downtime_cutover?)
    assert_not @deployer.send(:proxy_targets_container?),
               "caddy targets host:port, so the candidate needs its own port"
  end

  test "an unproxied app falls back to stop-first — its host port IS the service" do
    @app.server.update!(edge_type: "none")
    assert_not @deployer.send(:zero_downtime_cutover?)

    @app.server.update!(edge_type: "kamal_proxy")
    @app.update!(domain: nil)
    assert_not @deployer.send(:zero_downtime_cutover?),
               "with no domain there is no route to swap"
  end

  test "the candidate starts with NO host port binding, so it can run alongside" do
    ssh = FakeSsh.new
    cutover(ssh)

    run = ssh.commands.find { |c| c.start_with?("docker run -d") }
    assert_includes run, "--name app-#{@app.id}-r1-d#{@deployment.id}-abc1234"
    assert_not_includes run, "-p 3000:3000",
                        "binding the old container's port defeats running alongside"
    assert_includes run, "--network"
  end

  test "same-commit config redeploys get a new container name" do
    first = @app.release_container_name(@deployment.commit_sha, deployment_id: @deployment.id)
    @deployment.update!(status: "succeeded")
    later = @app.deployments.create!(status: "deploying", commit_sha: @deployment.commit_sha)
    second = @app.release_container_name(later.commit_sha, deployment_id: later.id)

    assert_not_equal first, second,
                     "reusing the serving name makes candidate cleanup remove the live release"
  end

  test "nothing stops the old container before the edge has been swapped" do
    ssh = FakeSsh.new
    cutover(ssh)

    swap = index_of(ssh, /kamal-proxy deploy/)
    stop = index_of(ssh, /docker stop/)

    assert swap, "expected an edge swap"
    assert stop, "expected the old container to be drained"
    assert stop > swap, "the old container must only stop AFTER traffic moved"
  end

  # What follows the lookups removes a container by name. It could be the serving one.
  test "a server that does not say what is running gets nothing removed or started" do
    [ "label=service=", 'docker ps -q -f "name=' ].each do |lookup|
      ssh = FakeSsh.new(fail_on: lookup)
      assert_equal false, cutover(ssh)[:start_candidate]
      assert_match(/did not say which containers/, @deployer.error.to_s)
      assert_empty ssh.commands.grep(/docker (rm|stop|run -d|update)|kamal-proxy deploy/)
    end
  end

  # The login shell's own warnings are on stderr before Docker is asked anything.
  test "a warning of the login shell is not taken for a container" do
    first_deploy = Class.new(FakeSsh) do
      def execute_with_status(cmd)
        return super unless cmd.start_with?("docker ps -q")

        @commands << cmd
        found = @commands.grep(/docker run -d/).any? && cmd.include?("name=^/app-") ? "newcid111\n" : ""
        warning = "bash: warning: setlocale: LC_ALL: cannot change locale\n"
        { success: true, exit_code: 0, stdout: found, stderr: warning, output: @last_output = found.presence || warning }
      end
    end

    ssh = first_deploy.new
    assert cutover(ssh)[:start_candidate]
    assert ssh.commands.any? { |c| c.start_with?("docker run -d") }, "the release was never started"
    assert_equal "newcid111", @app.reload.container_id
    assert_empty ssh.commands.grep(/bash:/)
  end

  test "an old release that will not stop is not a deploy that succeeded" do
    ssh = FakeSsh.new(fail_on: "docker stop oldcid999")
    assert_equal false, cutover(ssh)[:drain_previous_container]
    assert_empty ssh.commands.grep(/docker rm/).reject { |c| c.include?("docker rm -f #{@app.release_container_name(@deployment.commit_sha, deployment_id: @deployment.id)}") }
    assert_match(/both containers may still be running/, @deployment.reload.log.to_s)
  end

  test "the candidate is health-checked before any proxy mutation" do
    ssh = FakeSsh.new
    cutover(ssh)

    health = index_of(ssh, /curl -sf/)
    swap = index_of(ssh, /kamal-proxy deploy/)

    assert health, "expected a health check"
    assert health < swap, "must not move traffic to an unproven container"
  end

  # The gate now runs in a ONE-OFF container from the new image, BEFORE the candidate
  # is started. The property being protected is unchanged and stronger: the schema is
  # verified before traffic moves — and now before anything is created or destroyed,
  # so the same gate is safe on the stop-first path where the incumbent is already
  # gone by the time a candidate exists.
  test "schema gates pass before anything is started or traffic moves" do
    ssh = FakeSsh.new
    cutover(ssh)

    migrate = index_of(ssh, /docker run --rm .* db:migrate/)
    pending = index_of(ssh, /docker run --rm .* db:abort_if_pending_migrations/)
    candidate = index_of(ssh, /docker run -d --name app-#{@app.id}-r1/)
    swap = index_of(ssh, /kamal-proxy deploy/)

    assert migrate, "expected db:migrate in a one-off container"
    assert pending, "expected the pending-migration assertion"
    assert migrate < pending
    assert pending < candidate, "the schema gate must pass before the candidate is started"
    assert pending < swap, "traffic must not move before the schema gate passes"
  end

  # Stronger than before: a failed migration used to require discarding a candidate
  # that had already been created. Now the gate runs first, so there is nothing to
  # discard — and nothing was ever started, stopped, or published.
  test "a failed migration leaves the old release serving, having created nothing" do
    ssh = FakeSsh.new(fail_on: "db:migrate")
    results = cutover(ssh)

    assert_not results[:run_gated_migrations]
    assert_not ssh.commands.any? { |c| c.match?(/docker run -d --name app-#{@app.id}-r1/) },
               "no candidate should exist to discard"
    assert_not ssh.commands.any? { |c| c.include?("kamal-proxy deploy") }
    assert_not ssh.commands.any? { |c| c.match?(/docker stop oldcid999/) }
  end

  # The docker path already migrated from the new image before cutover. With a
  # migrate_command it runs THAT, with migration-only secrets in their own env file
  # — uploaded as file content, never in the command — and records the outcome.
  test "a configured migrate_command runs in the pre-cutover container with migration-only secrets" do
    @app.update!(migrate_command: "bin/migrate --all")
    @app.migration_env_variables.create!(key: "MIGRATOR_DATABASE_URL", value: "postgres://owner:pw5555@db/x")
    ssh = FakeSsh.new
    cutover(ssh)

    migrate = index_of(ssh, %r{docker run --rm --log-driver none .* shop:abc1234def bin/migrate --all})
    candidate = index_of(ssh, /docker run -d --name app-#{@app.id}-r1/)
    assert migrate, ssh.commands.inspect
    assert migrate < candidate, "the migration must pass before anything is started"
    refute(ssh.commands.any? { |c| c.include?("db:migrate") && !c.include?("abort_if") },
           "the configured command replaces db:migrate")
    assert(ssh.commands.any? { |c| c.include?("db:abort_if_pending_migrations") }, "the gate stays as the check")
    refute_includes ssh.commands.join("\n"), "pw5555"
    upload = ssh.uploads.find { |content, _, _| content.include?("MIGRATOR_DATABASE_URL=") }
    assert upload, "migration-only secret must travel as file content"
    assert_equal 0o600, upload[2]
    assert(ssh.commands.any? { |c| c.match?(/rm -rf .*conductor-env-.*-migrate/) }, "the migration env file is removed")
    assert_equal "succeeded", @deployment.reload.migration["status"]
  end

  # Audit round 2: a failing migration prints its connection string bare, with no
  # KEY= in front, and assignment-based scrubbing cannot see it.
  test "a bare secret in the migration's output is redacted from the log and the record" do
    @app.update!(migrate_command: "bin/migrate")
    @app.migration_env_variables.create!(key: "MIGRATOR_DATABASE_URL", value: "postgres://owner:pw4321@db/x")
    ssh = FakeSsh.new(fail_on: "bin/migrate")
    ssh.define_singleton_method(:output_for) { |cmd| cmd.include?("bin/migrate") ? "could not connect: postgres://owner:pw4321@db/x" : "" }
    cutover(ssh)

    refute_includes @deployment.reload.migration["output"], "pw4321"
    refute_includes @deployment.log.to_s, "pw4321"
  end

  test "a secret pasted into the command is redacted before it is shell-escaped for the log" do
    @app.migration_env_variables.create!(key: "MIGRATOR_TOKEN", value: "ab$cd9")
    @app.update_columns(migrate_command: "bin/migrate --token ab$cd9")
    ssh = FakeSsh.new
    cutover(ssh)

    refute_includes @deployment.reload.log.to_s, "ab\\$cd9"
    refute_includes @deployment.log.to_s, "ab$cd9"
  end

  test "a secret spelled with shell escapes in the command is still redacted everywhere it is shown" do
    @app.migration_env_variables.create!(key: "MIGRATOR_TOKEN", value: "release$token42")
    @app.update_columns(migrate_command: 'bin/migrate --token release\\$token42')
    ssh = FakeSsh.new
    cutover(ssh)

    log = @deployment.reload.log.to_s
    refute_includes log, "token42"
    refute_includes @deployment.migration["command"], "token42"
  end

  test "migration-only secrets are not in the release container's env file" do
    @app.update!(migrate_command: "bin/migrate")
    @app.env_variables.create!(key: "RUNTIME_SECRET", value: "rt", secret: true)
    @app.migration_env_variables.create!(key: "MIGRATOR_DATABASE_URL", value: "postgres://owner:pw@db/x")
    ssh = FakeSsh.new
    cutover(ssh)

    runtime_upload = ssh.uploads.find { |content, path, _| content.include?("RUNTIME_SECRET=") && !path.include?("-migrate") }
    assert runtime_upload
    refute_includes runtime_upload[0], "MIGRATOR_DATABASE_URL"
  end

  test "a failed configured migration stops before anything starts and records the failure" do
    @app.update!(migrate_command: "bin/migrate")
    ssh = FakeSsh.new(fail_on: "bin/migrate")
    results = cutover(ssh)

    assert_not results[:run_gated_migrations]
    assert_not ssh.commands.any? { |c| c.match?(/docker run -d --name app-#{@app.id}-r1/) }
    assert_equal "failed", @deployment.reload.migration["status"]
    assert_equal 5, @deployment.migration["exit_code"]
  end

  test "requested seeds run in the candidate and are recorded before cutover" do
    @app.update!(seed_on_next_deploy: true)
    ssh = FakeSsh.new
    cutover(ssh)

    seed = index_of(ssh, /docker exec .* db:seed/)
    swap = index_of(ssh, /kamal-proxy deploy/)

    assert seed
    assert seed < swap
    assert @app.seed_applications.last.proven?
    refute @app.reload.seed_on_next_deploy?
  end

  test "the edge is swapped to the candidate, not the old container" do
    ssh = FakeSsh.new
    cutover(ssh)

    publish = ssh.commands.find { |c| c.include?("kamal-proxy deploy") }
    assert_includes publish, "newcid111:3000"
    assert_not_includes publish, "oldcid999"
  end

  # The failure that matters: a bad release must be a failed deploy, not an outage.
  test "an unhealthy candidate is discarded and the old container keeps serving" do
    ssh = FakeSsh.new(healthy: false)
    results = cutover(ssh)

    assert_not results[:health_check_candidate], "health check should fail"
    assert ssh.commands.any? { |c| c.match?(/docker rm -f .*app-#{@app.id}-r1/) },
           "the candidate must be removed"
    assert_not ssh.commands.any? { |c| c.include?("kamal-proxy deploy") },
               "traffic must never move to an unhealthy candidate"
    assert_not ssh.commands.any? { |c| c.match?(/docker stop oldcid999/) },
               "the previous release must be left serving"
  end

  # --- Caddy: same guarantees, different mechanism ---

  test "a caddy candidate binds its OWN loopback port, not the live one" do
    @app.server.update!(edge_type: "caddy")
    ssh = FakeSsh.new
    fake_edge = Object.new
    def fake_edge.publish(**) = { route_id: "r1" }
    Edge.stub(:for, ->(*, **) { fake_edge }) { cutover(ssh) }

    run = ssh.commands.find { |c| c.start_with?("docker run -d") }
    assert_match(/-p 127\.0\.0\.1:\d+:3000/, run, "candidate needs its own host port")
    assert_not_includes run, "-p 3000:3000", "must not contend for the live port"
  end

  test "a caddy candidate separates the published port from the Rails runtime port" do
    @app.server.update!(edge_type: "caddy")
    @app.update!(port: 9080)
    ssh = FakeSsh.new
    cutover(ssh)

    run = ssh.commands.find { |c| c.start_with?("docker run -d") }
    assert_match(/-p 127\.0\.0\.1:\d+:3000/, run,
                 "the candidate host port must forward to Rails' internal port")
    assert_includes run, "-e PORT=3000"
    assert_not_includes run, ":9080", "9080 is the stable host publish port, not a container port"
  end

  test "a configured PORT overrides the default Rails runtime port" do
    @app.server.update!(edge_type: "caddy")
    @app.update!(port: 9080)
    @app.env_variables.create!(key: "PORT", value: "4000")
    ssh = FakeSsh.new
    cutover(ssh)

    run = ssh.commands.find { |c| c.start_with?("docker run -d") }
    assert_match(/-p 127\.0\.0\.1:\d+:4000/, run)
    assert_includes run, "-e PORT=4000"
  end

  test "a candidate receives the derived dedicated DATABASE_URL without logging it" do
    cluster = @org.database_clusters.create!(server: @server, name: @app.dedicated_db_container_name,
                                             container_name: @app.dedicated_db_container_name,
                                             admin_username: "conductor", admin_password: "x", port: 5432)
    cluster.databases.create!(organization: @org, app: @app, name: "shop",
                              username: "shop", password: "top-secret", status: "active")
    ssh = FakeSsh.new
    cutover(ssh)

    # The derived DATABASE_URL carries the database password, and it used to ride on
    # the docker run command line — readable in the host process table for the life
    # of the command. It now travels in a 0600 file uploaded over scp.
    run = ssh.commands.find { |c| c.start_with?("docker run -d") }
    assert_includes run, "--env-file"
    assert_not_includes run, "top-secret", "a password must not be an argv element"

    content, path, mode = ssh.uploads.to_a.first
    assert_includes content.to_s, "DATABASE_URL=", "the candidate must still receive it"
    assert_includes content.to_s, "top-secret"
    assert_equal 0o600, mode
    assert_includes path.to_s, "conductor-env"

    display = @deployment.reload.log.to_s
    assert_not_includes display, "top-secret"
  end

  test "a caddy candidate is probed on its own port, then Caddy is repointed at it" do
    @app.server.update!(edge_type: "caddy")
    ssh = FakeSsh.new
    @deployer.stub(:ssh, ssh) do
      @deployer.stub(:sleep, nil) do
        @deployer.send(:start_candidate)
        @deployer.send(:health_check_candidate)
      end
    end
    port = @deployer.send(:candidate_host_port)

    health = ssh.commands.find { |c| c.include?("curl -sf") }
    assert_includes health, "127.0.0.1:#{port}", "probe the candidate's own port"
  end

  test "a free port is probed for, not assumed" do
    @app.server.update!(edge_type: "caddy")
    ssh = FakeSsh.new
    @deployer.stub(:ssh, ssh) { @deployer.send(:candidate_host_port) }

    assert ssh.commands.any? { |c| c.include?("{{.Ports}}") },
           "must ask docker whether the port is taken"
    assert_not ssh.commands.any? { |c| c.include?("ss -ltn") },
               "`ss ... || echo FREE` reported a MISSING ss as free — exactly backwards"
  end

  # head -n1 returned ONE id, so a second leftover survived — reintroducing the
  # split-container condition this step exists to prevent.
  test "stop-first removes EVERY container wearing the app's identity" do
    @app.server.update!(edge_type: "none")
    ssh = FakeSsh.new
    @deployer.stub(:ssh, ssh) { @deployer.send(:stop_old_container) }

    cmd = ssh.commands.join(" ")
    assert_includes cmd, "for cid in $(docker ps -aq", "must iterate every match, not take the first"
    assert_includes cmd, "for s in app-#{@app.id}"
  end

  # The commands run here, against a docker that keeps its containers in a file of
  # "id label name" lines and will not stop the one called stuck.
  test "stop-first starts nothing until the server says that nothing of the app runs" do
    docker = <<~'SH'
      #!/bin/sh
      verb=$1; for last; do :; done
      case "$verb" in
        ps) [ ! -e "$STATE.down" ] || exit 1
            for f; do case "$f" in
              label=*) awk -v l="${f#label=service=}" '$2 == l { print $1 }' "$STATE" ;;
              name=*) awk -v n="${f#name=}" '("/" $3) ~ n { print $1 }' "$STATE" ;;
            esac; done ;;
        stop) [ "$last" != stuck ] && grep -v "^$last " "$STATE" > "$STATE.new"; mv "$STATE.new" "$STATE" ;;
      esac
    SH
    old = "one app-#{@app.id} app-x\ntwo app-#{@app.id} app-y\nother app-0 app-z\n"
    { old => true, "" => true, "#{old}stuck app-#{@app.id} app-s\n" => false, "stuck none #{@app.container_name}\n" => false }.each do |running, expected|
      in_a_sandbox(files: { "docker" => docker, "state" => running }) do |dir|
        File.chmod(0o755, "#{dir}/docker")
        shell = method(:run_shell)
        ssh = Object.new
        ssh.define_singleton_method(:execute_with_status) do |command|
          out, err, status = shell.call(command, env: { "PATH" => "#{dir}:#{ENV['PATH']}", "STATE" => "#{dir}/state" })
          { success: status.zero?, exit_code: status, stdout: out, stderr: err, output: out.presence || err }
        end
        @app.deployments.update_all(status: "failed")
        deployer = AppDeployer.new(@app, @app.deployments.create!(status: "deploying", commit_sha: "abc1234def"))
        assert_equal expected, deployer.stub(:ssh, ssh) { deployer.send(:stop_old_container) }, running
        assert_includes File.read("#{dir}/state"), "other", "a neighbour was stopped" if running.include?("other")
        FileUtils.touch("#{dir}/state.down")
        assert_equal false, deployer.stub(:ssh, ssh) { deployer.send(:stop_old_container) }, "no answer passed for nothing running"
      end
    end
  end

  test "a start whose end was lost leaves no second release behind" do
    ssh = FakeSsh.new(fail_on: "docker run -d")
    assert_equal false, cutover(ssh)[:start_candidate]
    name = @app.release_container_name(@deployment.commit_sha, deployment_id: @deployment.id)
    assert ssh.commands.rindex { |c| c.include?("docker rm -f #{name}") } > index_of(ssh, /docker run -d/)
    assert_empty ssh.commands.grep(/docker stop|kamal-proxy deploy/)
  end

  test "the previous container is resolved by service label, not a fixed name" do
    ssh = FakeSsh.new
    cutover(ssh)

    assert ssh.commands.any? { |c| c.include?("label=service=app-#{@app.id}") },
           "a Kamal-era or renamed app is not findable by the fixed name"
  end
end
