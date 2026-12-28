require "test_helper"
require_relative "../support/fake_caddy_host"

# Rollback for docker apps — possible only because releases are now SHA-tagged
# and retained (ADR 0003).
class DockerRollbackTest < ActiveSupport::TestCase
  class FakeSsh
    attr_reader :commands

    # `present:` controls whether the target image is found on the host.
    def initialize(present: true, container: "newcid123", boot: true)
      @commands = []
      @present = present
      @container = container
      @boot = boot
    end

    # Sensitive values travel as file CONTENT, so the double needs the seam or the
    # rollback would appear to work while writing nothing.
    attr_reader :uploads
    def upload_content(content, path, mode: nil)
      (@uploads ||= []) << [ content, path, mode ]
      true
    end

    def error = nil

    def execute_with_status(cmd)
      @commands << cmd
      return { success: true, output: (@present ? "PRESENT" : ""), stderr: "" } if cmd.include?("image inspect")
      return { success: true, stdout: "livecid777", output: "livecid777", stderr: "" } if cmd.include?("label=service=")
      return { success: @boot, output: @boot ? "" : "", stderr: @boot ? "" : "boom" } if cmd.start_with?("docker run")
      return { success: true, stdout: @container, output: @container, stderr: "" } if cmd.include?("docker ps -q")

      { success: true, output: "", stderr: "" }
    end
  end

  setup do
    @org = Organization.create!(name: "Acme")
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.1",
                                   edge_type: "kamal_proxy")
    @app = @org.apps.create!(name: "Shop", slug: "shop", server: @server, deploy_method: "docker",
                             port: 3000, image_name: "shop", domain: "shop.example.com",
                             repository_url: "https://github.com/x/y.git")
    @deployment = @app.deployments.create!(status: "pending")
  end

  test "boots the previously-shipped tag without rebuilding" do
    ssh = FakeSsh.new

    assert DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234")

    run = ssh.commands.find { |c| c.start_with?("docker run") }
    assert_includes run, "shop:abc1234"
    assert_not ssh.commands.any? { |c| c.include?("docker build") }, "rollback must not rebuild"
    assert_equal "succeeded", @deployment.reload.status
  end

  # The failure that would turn a bad release into an outage.
  test "refuses BEFORE stopping the container when the image is gone" do
    ssh = FakeSsh.new(present: false)

    assert_not DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("longgone")

    assert_not ssh.commands.any? { |c| c.start_with?("docker stop") },
               "must not stop a working container it cannot replace"
    assert_equal "failed", @deployment.reload.status
    assert_match(/retained releases/i, @deployment.reload.log.to_s)
  end

  test "stops nothing while another change to the app's route will not end" do
    ssh = FakeSsh.new
    EdgeLock.stub(:hold, ->(*, **) { raise EdgeLock::Busy, "another change is still running" }) do
      assert_not DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234")
    end
    assert_empty ssh.commands.grep(/docker (stop|rm|run)/)
    assert_match(/Nothing was stopped/, @deployment.reload.log.to_s)
  end

  # The hostname before this one still works, by way of the container that would go.
  test "stops nothing when the domain is another app's, or the proxy cannot be asked" do
    @org.apps.create!(name: "Other", server: @server, deploy_method: "docker", container_id: "ffffffffffff")
    @deployment.update!(status: "failed")
    { { success: true, output: "blog-web  shop.example.com  ffffffffffff:80  running  yes\n", stderr: "" } => /already used by something else/,
      { success: false, output: "", stderr: "gone" } => /could not read the current routes/i }.each do |answer, said|
      deployment = @app.deployments.create!(status: "pending")
      ssh = FakeSsh.new
      ssh.define_singleton_method(:execute_with_status) { |cmd| cmd.include?("kamal-proxy ls") ? answer : super(cmd) }
      assert_not DockerRollback.new(@app, deployment, ssh: ssh).rollback!("abc1234")
      assert_empty ssh.commands.grep(/docker (stop|rm|run)/)
      assert_match said, deployment.reload.log
      assert_match(/Nothing was stopped/, deployment.log)
    end
  end

  # The route still says the container that has just been removed.
  test "a route that was the app's before its container went is the app's after that" do
    @app.update_columns(route_status: "pending", container_id: "aaaaaaaaaaaa")
    ssh = FakeSsh.new
    ssh.define_singleton_method(:execute_with_status) do |cmd|
      next super(cmd) unless cmd.include?("kamal-proxy ls")
      { success: true, output: "shop-example-com  shop.example.com  aaaaaaaaaaaa:3000  running  yes\n", stderr: "" }
    end
    assert DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234"), @deployment.reload.log
    assert_match(/--target newcid123:3000/, ssh.commands.grep(/kamal-proxy deploy/).sole)
  end

  test "the container is on record without a domain too, for one that is saved later" do
    @app.update!(domain: nil)
    assert DockerRollback.new(@app, @deployment, ssh: FakeSsh.new).rollback!("abc1234")
    assert_equal "newcid123", @app.reload.container_id
  end

  # Docker's name filter takes any part of a name. These answer as Docker does.
  { "a neighbour whose name begins the same" => [ "/conductor-shop-admin", "abc1234" ],
    "the old container, which would not go away" => [ "/conductor-shop", "0ldc0de" ] }.each do |what, (name, release)|
    test "#{what} does not pass for a release that stopped at once" do
      @app.update_columns(domain: nil, container_id: "livecid777")
      ssh = FakeSsh.new
      ssh.define_singleton_method(:execute_with_status) do |cmd|
        next super(cmd) unless cmd.start_with?("docker ps -q") && cmd.include?("name=")
        found = name.match?(cmd[/name=([^\s"]+)/, 1]) && [ nil, release ].include?(cmd[/conductor\.release=(\S+)/, 1])
        { success: true, output: found ? "0therc0nta1n\n" : "", stderr: "" }
      end
      assert_not DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234")
      assert_match(/exited immediately/, @deployment.reload.log)
      assert_equal "livecid777", @app.reload.container_id
    end
  end

  test "a domain saved while the rollback waited for its turn is the one that is routed" do
    ssh = FakeSsh.new
    waited = ->(*, **, &work) { App.find(@app.id).update_columns(domain: "new.example.com"); work.call }
    EdgeLock.stub(:hold, waited) { assert DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234") }
    assert_match(/--host new\.example\.com/, ssh.commands.grep(/kamal-proxy deploy/).sole)
  end

  # The older release may not have the path the app is checked at today.
  test "an older release that only answers at /up is routed all the same" do
    @app.update!(health_check_path: "/healthz")
    ssh = FakeSsh.new
    ssh.define_singleton_method(:execute_with_status) do |cmd|
      next super(cmd) unless cmd.include?("--health-check-path")
      @commands << cmd
      { success: false, output: "", stderr: "Error: target failed to become healthy within configured timeout (30s)" }
    end
    assert DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234")
    assert_equal 2, ssh.commands.grep(/kamal-proxy deploy/).size
  end

  test "repoints a container-targeting edge at the rolled-back container" do
    ssh = FakeSsh.new

    DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234")

    publish = ssh.commands.find { |c| c.include?("kamal-proxy deploy") }
    assert publish, "a rollback replaces the container, so the edge must follow"
    assert_includes publish, "newcid123:3000"
  end

  test "leaves a caddy edge alone" do
    @app.server.update!(edge_type: "caddy")
    ssh = FakeSsh.new

    DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234")

    assert_not ssh.commands.any? { |c| c.include?("kamal-proxy") }
  end

  test "carries the same labels a deploy does, so ops tooling still finds it" do
    ssh = FakeSsh.new
    DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234")

    run = ssh.commands.find { |c| c.start_with?("docker run") }
    assert_includes run, "--label service=app-#{@app.id}"
    assert_includes run, "--label conductor.release=abc1234"
  end

  # After a zero-downtime deploy the live container is app-<id>-r<rev>-<sha>;
  # stopping only the legacy name would leave it running alongside the rollback.
  test "stops the container that is ACTUALLY serving, resolved by label" do
    ssh = FakeSsh.new
    DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234")

    assert ssh.commands.any? { |c| c.include?("label=service=app-#{@app.id}") },
           "must resolve the live container by label"
    assert ssh.commands.any? { |c| c.include?("docker stop livecid777") },
           "must stop the live release container, not just the legacy name"
  end

  test "every release an interrupted cutover left is stopped, and one that will not stop ends the rollback" do
    two = Class.new(FakeSsh) do
      attr_accessor :stuck
      def execute_with_status(cmd)
        return super.merge(success: cmd.exclude?(stuck.to_s)) if stuck && cmd.start_with?("docker stop")

        cmd.include?("label=service=") ? super.merge(stdout: "cid1\ncid2\n") : super
      end
    end

    ssh = two.new
    assert DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234")
    %w[cid1 cid2].each { |cid| assert ssh.commands.any? { |c| c.start_with?("docker stop #{cid}") }, cid }

    ssh = two.new.tap { |s| s.stuck = "cid2" }
    rollback = DockerRollback.new(@app, @app.deployments.create!(status: "pending"), ssh: ssh)
    refute rollback.rollback!("abc1234")
    assert_match(/cid2.*started again/, rollback.error)
    assert_includes ssh.commands, "docker start cid1 cid2 >/dev/null 2>&1"
    assert ssh.commands.none? { |c| c.start_with?("docker rm") }, "nothing is removed until all have stopped"
    assert ssh.commands.none? { |c| c.start_with?("docker run") }
  end

  test "a server that will not list its containers is not one without any" do
    silent = Class.new(FakeSsh) do
      def execute_with_status(cmd) = cmd.include?("label=service=") ? super.merge(success: false, output: nil) : super
    end.new
    rollback = DockerRollback.new(@app, @deployment, ssh: silent)
    refute rollback.rollback!("abc1234")
    assert_match(/Nothing was stopped/, rollback.error)
    assert silent.commands.none? { |c| c.start_with?("docker stop", "docker run") }
  end

  test "a warning of the login shell is not a container that runs" do
    warns = Class.new(FakeSsh) do
      def execute_with_status(cmd)
        super.then { |r| cmd.include?("docker ps -q") ? r.merge(stdout: "", stderr: "bash: warning", output: "bash: warning") : r }
      end
    end.new
    rollback = DockerRollback.new(@app, @deployment, ssh: warns)
    refute rollback.rollback!("abc1234")
    assert_match(/exited immediately/, rollback.error)
    assert_empty warns.commands.grep(/bash:/)
  end

  # The start's own status can be lost, and a container that would not go away keeps the name.
  test "what runs by name and release decides whether a rollback started" do
    { "abc1234" => true, "older99" => false }.each do |release, rolled_back|
      ssh = Class.new(FakeSsh) do
        attr_accessor :release
        def execute_with_status(cmd)
          other = cmd.include?("conductor.release=") && cmd.start_with?("docker ps") && cmd.exclude?("conductor.release=#{release} ")
          other ? super.merge(stdout: "", output: "") : super
        end
      end.new(boot: false)
      ssh.release = release
      @app.deployments.update_all(status: "failed")
      rollback = DockerRollback.new(@app, @app.deployments.create!(status: "pending"), ssh: ssh)
      assert_equal rolled_back, rollback.rollback!("abc1234") ? true : false, rollback.error
      assert_equal rolled_back, ssh.commands.any? { |c| c.include?("kamal-proxy deploy") }
    end
  end

  test "the command that stops a release says whether it is gone" do
    ssh = FakeSsh.new
    DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234")
    stop = ssh.commands.find { |c| c.start_with?("docker stop livecid777") }
    in_a_sandbox do |dir|
      { "" => 0, "echo livecid777" => 1, "exit 1" => 1 }.each do |answer, status|
        File.write("#{dir}/docker", "#!/bin/sh\n[ \"$1\" = ps ] || exit 1\n#{answer}\n")
        File.chmod(0o755, "#{dir}/docker")
        assert_equal status, run_shell(stop, env: { "PATH" => dir }).last, answer
      end
    end
  end

  test "a caddy edge is repointed too — it pointed at the container we removed" do
    @app.server.update!(edge_type: "caddy")
    release = "127.0.0.1:#{@app.candidate_ports.first}"
    host = FakeCaddyHost.new(@app.domain => release, "www.#{@app.domain}" => release)
    roll_back_behind(host)

    assert_equal [ "127.0.0.1:3000" ], host.upstreams.values.uniq, "every hostname must follow the rollback"
  end

  # Only the container that goes says whose that port is.
  test "a name the app had before follows a caddy rollback too" do
    @app.server.update!(edge_type: "caddy")
    release = "127.0.0.1:#{@app.candidate_ports.first}"
    host = FakeCaddyHost.new("old-name.example.net" => release)
    ssh = FakeSsh.new
    ssh.define_singleton_method(:execute_with_status) do |cmd|
      next super(cmd) unless cmd.include?("{{.Ports}}")
      { success: true, output: (commands.grep(/docker rm/).empty? ? "#{release}->3000/tcp\n" : "0.0.0.0:3000->3000/tcp\n"), stderr: "" }
    end
    roll_back_behind(host, ssh: ssh)
    assert_equal "127.0.0.1:3000", host.upstreams["old-name.example.net"]
  end

  test "a caddy rollback publishes the host port to the Rails runtime port" do
    @app.server.update!(edge_type: "caddy")
    @app.update!(port: 9080)
    host = FakeCaddyHost.new
    ssh = roll_back_behind(host)

    run = ssh.commands.find { |c| c.start_with?("docker run") }
    assert_includes run, "-p 9080:3000"
    assert_includes run, "-e PORT=3000"
    assert_equal({ @app.domain => "127.0.0.1:9080" }, host.upstreams)
  end

  def roll_back_behind(host, ssh: FakeSsh.new)
    @app.server.stub(:ssh_configured?, true) do
      edge = Edge::CaddyAdapter.new(@app.server, client: CaddyClient.new(@app.server, ssh_connection: host))
      Edge.stub(:for, ->(*, **) { edge }) { DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234") }
    end
    ssh
  end

  test "a container that exits immediately fails the rollback" do
    ssh = FakeSsh.new(container: "")

    assert_not DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234")
    assert_match(/exited immediately|did not start/i, @deployment.reload.log.to_s)
  end

  test "a server that does not answer after the start is not taken for a release that stopped" do
    ssh = FakeSsh.new
    ssh.define_singleton_method(:execute_with_status) do |cmd|
      cmd.start_with?("docker ps -q") && cmd.include?("name=") ? { success: false, output: "", stderr: "" } : super(cmd)
    end
    assert_not DockerRollback.new(@app, @deployment, ssh: ssh).rollback!("abc1234")
    assert_match(/did not answer/, @deployment.reload.log)
    assert_no_match(/exited immediately/, @deployment.log)
  end

  test "a blank version fails rather than booting something arbitrary" do
    assert_not DockerRollback.new(@app, @deployment, ssh: FakeSsh.new).rollback!("")
    assert_equal "failed", @deployment.reload.status
  end

  test "the job routes docker apps to DockerRollback and native apps to a clear failure" do
    @app.update!(deploy_method: "native")
    RollbackAppJob.perform_now(@deployment.id, "abc1234")

    assert_equal "failed", @deployment.reload.status
    assert_match(/not supported for native/i, @deployment.reload.log.to_s)
  end
  # A ROLLBACK THAT BOOTS WITHOUT ITS SECRETS still starts, still passes a
  # `docker ps` check, and is broken in a way nothing here would notice. The env
  # file is referenced by --env-file, so it has to be written first.
  test "the env file is uploaded before the rolled-back container is created" do
    @app.env_variables.create!(key: "API_TOKEN", value: "s3cr3t-value", secret: true)
    ssh = FakeSsh.new

    DockerRollback.new(@app.reload, @deployment, ssh: ssh).rollback!("abc1234")

    assert ssh.uploads.to_a.any?, "the file must be written, not merely referenced"
    content, _path, mode = ssh.uploads.first
    assert_includes content.to_s, "API_TOKEN=s3cr3t-value"
    assert_equal 0o600, mode

    run_idx = ssh.commands.index { |c| c.to_s.start_with?("docker run") }
    assert run_idx, "expected a docker run"
    assert_empty ssh.commands[0..run_idx].grep(/s3cr3t-value/),
                 "no command up to and including the run may carry the value"
  end

  # A FAILED UPLOAD MUST STILL TIDY. Removing only after run_command covered exactly
  # one exit path: an upload that failed part-way, or an exception mid-swap, left a
  # 0600 file of live credentials on the host.
  test "the env file is removed even when the rollback fails before the run" do
    @app.env_variables.create!(key: "API_TOKEN", value: "s3cr3t-value", secret: true)
    ssh = FakeSsh.new
    def ssh.upload_content(*, **) = false

    DockerRollback.new(@app.reload, @deployment, ssh: ssh).rollback!("abc1234")

    assert ssh.commands.any? { |c| c.to_s.include?("rm -rf") },
           "cleanup must cover the upload failure, not just the run"
  end

  # THE ENSURE MUST NOT ABANDON THE ROLLBACK. Reporting a cleanup problem runs inside
  # an ensure, so an exception escaping there skips everything after — a successful
  # swap would never reach republish_edge and traffic would point at a container that
  # no longer exists. Tidying up is not worth an outage.
  test "a rollback survives cleanup reporting that itself fails" do
    @app.env_variables.create!(key: "API_TOKEN", value: "s3cr3t", secret: true)
    ssh = FakeSsh.new
    def ssh.execute_with_status(cmd)
      return { success: false, output: "", stderr: "rm denied" } if cmd.to_s.include?("rm -rf")

      super
    end

    r = DockerRollback.new(@app.reload, @deployment, ssh: ssh)
    # Only the CLEANUP report fails, so this exercises the ensure rather than
    # breaking every other message the rollback emits.
    def r.log(msg)
      raise "logging is down" if msg.to_s.include?("environment file")

      super
    end

    assert_nothing_raised { r.rollback!("abc1234") }
  end
end
