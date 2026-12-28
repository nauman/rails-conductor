require "test_helper"

class AppTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    user = User.create!(email: "app-test@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "10.0.0.9",
                                   ssh_key: @key, ssh_user: "deploy")
    @app = @org.apps.create!(name: "Appone", slug: "appone", server: @server, deploy_method: "kamal",
                             repository_url: "https://github.com/pavelabs/appone.git", branch: "main")
    @user = user
  end

  test "deployment_report_path is the per-app CI report endpoint" do
    assert_equal "/webhooks/#{@app.id}/deployment", @app.deployment_report_path
  end

  test "published_port never falls back to the container runtime port" do
    @app.env_variables.create!(key: "PORT", value: "4567")

    assert_equal 4567, @app.runtime_port
    assert_nil @app.published_port,
      "a container listener is not a host-published port and must never become a Caddy upstream"
  end

  test "seed_on_next_deploy is rejected on a non-Kamal app (model-enforced, every path)" do
    docker = @org.apps.create!(name: "Dock", slug: "dock", server: @server, deploy_method: "docker",
                               repository_url: "https://github.com/x/y.git")
    docker.seed_on_next_deploy = true
    refute docker.valid?, "docker/native apps must not accept the seed flag"
    assert_match(/Kamal/i, docker.errors[:seed_on_next_deploy].join)
  end

  test "seed_on_next_deploy is allowed on a Kamal app" do
    @app.seed_on_next_deploy = true
    assert @app.valid?, @app.errors.full_messages.join(", ")
  end

  test "log_tail_command for a Kamal app resolves the container by service label, not conductor-<slug>" do
    cmd = @app.log_tail_command(300)
    # Kamal containers are never named conductor-<slug> — must not guess that.
    refute_includes cmd, "conductor-appone"
    # Resolves by the service candidate (slug) the same way status sync does.
    assert_includes cmd, "label=service=$s"
    assert_includes cmd, "appone"
    assert_includes cmd, "docker logs --tail 300"
  end

  # A zero-downtime deploy runs the app as app-<id>-r<rev>-<sha>, so the fixed
  # name finds nothing; resolve by label with the legacy name as fallback.
  # The stable key is shared by every revision, so matching it alone can select a
  # container from a previous shape — a console or cron task in a stale release.
  test "strict resolution narrows to the CURRENT infra revision first" do
    docker = @org.apps.create!(name: "Rev", slug: "rev", server: @server, deploy_method: "docker",
                               repository_url: "https://github.com/x/y.git")
    docker.update_columns(infra_revision: 4)
    shell = docker.reload.resolve_container_shell

    assert_includes shell, "label=conductor.infra_revision=4"
    assert shell.index("infra_revision=4") < shell.index("for s in"),
           "the revision-narrowed lookup must be tried before the broad one"
  end

  test "broad resolution does NOT narrow by revision — it is for acting on leftovers" do
    docker = @org.apps.create!(name: "Broad", slug: "broad", server: @server, deploy_method: "docker",
                               repository_url: "https://github.com/x/y.git")

    assert_not_includes docker.resolve_container_shell(strict: false), "conductor.infra_revision"
  end

  test "log_tail_command for a docker app resolves the container by label" do
    docker = @org.apps.create!(name: "Dock", slug: "dock", server: @server, deploy_method: "docker",
                               repository_url: "https://github.com/x/y.git")
    cmd = docker.log_tail_command(300)

    assert_includes cmd, "for s in app-#{docker.id}"
    assert_includes cmd, %(docker logs --tail 300 "$cid")
    assert_includes cmd, "name=^/conductor-dock$", "legacy containers stay reachable"
  end

  # The previous release is found by its name and then stopped: a neighbour whose name only
  # begins, ends or looks the same must never be the answer.
  test "a container is found by its whole name" do
    app = @org.apps.create!(name: "My Shop", slug: "my.shop", server: @server, deploy_method: "docker")
    # Docker's own rule: the filter is a pattern, looked for anywhere in "/name". It answers
    # with ids; names say more here.
    docker = <<~'SH'
      #!/bin/sh
      for argument; do case "$argument" in name=*) grep -E "${argument#name=}" "$RUNNING" ;; esac; done; true
    SH
    neighbours = "/conductor-my.shop-staging\n/old/conductor-my.shop\n/conductor-my-shop\n"
    { neighbours => "", "#{neighbours}/conductor-my.shop\n" => "/conductor-my.shop\n" }.each do |running, expected|
      in_a_sandbox(files: { "docker" => docker, "running" => running }) do |dir|
        File.chmod(0o755, "#{dir}/docker")
        answer = run_shell(app.running_container_command(app.container_name),
                           env: { "PATH" => "#{dir}:#{ENV['PATH']}", "RUNNING" => "#{dir}/running" })
        assert_equal [ expected, "", 0 ], answer
      end
    end
  end

  test "a container counts as stopped only when Docker says it no longer runs" do
    app = @org.apps.create!(name: "Shop", server: @server, deploy_method: "docker")
    { "stops" => [ 0, "", 0, 0 ], "is gone already" => [ 1, "", 0, 0 ], "keeps running" => [ 1, "abc123", 0, 1 ],
      "nobody can tell" => [ 1, "", 1, 1 ] }.each do |what, (stop, still, listing, expected)|
      docker = "#!/bin/sh\ncase \"$1\" in stop) exit #{stop} ;; ps) echo #{still}; exit #{listing} ;; esac\n"
      in_a_sandbox(files: { "docker" => docker }) do |dir|
        File.chmod(0o755, "#{dir}/docker")
        _, _, status = run_shell(app.stop_container_command("abc123"), env: { "PATH" => "#{dir}:#{ENV['PATH']}" })
        assert_equal expected, status, what
      end
    end
  end

  test "log_tail_command for a native app tails the user journal" do
    native = @org.apps.create!(name: "Nat", slug: "nat", server: @server, deploy_method: "native",
                               repository_url: "https://github.com/x/z.git")
    assert_includes native.log_tail_command(300), "journalctl --user -u #{native.service_name}"
  end

  test "start_deployment! creates a deployment and enqueues the job when none is in flight" do
    assert_enqueued_with(job: DeployAppJob) do
      deployment, status, = @app.start_deployment!(user: @user)
      assert_equal :started, status
      assert deployment.persisted?
      assert deployment.in_progress?
    end
  end

  test "start_deployment! returns the existing deployment as already_running, no second job" do
    existing, = @app.start_deployment!(user: @user)

    assert_no_enqueued_jobs do
      deployment, status, = @app.start_deployment!(user: @user)
      assert_equal :already_running, status
      assert_equal existing.id, deployment.id
    end
    assert_equal 1, @app.deployments.in_progress.count, "must not create a second in-flight deployment"
  end

  test "start_deployment! blocks (no job) when the preflight fails, and persists the attempt" do
    @app.update!(deploy_hold: true, deploy_hold_reason: "thread owed")
    assert_no_enqueued_jobs do
      deployment, status, preflight = @app.start_deployment!(user: @user, commit_sha: "abc123")
      assert_equal :blocked, status
      # The refused attempt is durable + auditable, not dropped.
      assert deployment.persisted?
      assert_equal "blocked", deployment.status
      assert_equal "abc123", deployment.commit_sha
      refute deployment.in_progress?
      assert preflight.blocked?
      assert deployment.preflight_blockers.any? { |b| b["key"] == "threads" }
    end
  end

  test "forcing past a block enqueues a deploy and records that it was forced + which blockers" do
    @app.update!(deploy_hold: true, deploy_hold_reason: "thread owed")
    assert_enqueued_with(job: DeployAppJob) do
      deployment, status, = @app.start_deployment!(user: @user, force: true)
      assert_equal :started, status
      assert deployment.forced?, "a forced override must be recorded"
      assert deployment.preflight_blockers.any? { |b| b["key"] == "threads" }
    end
  end

  test "a normal (unblocked) deploy is not marked forced" do
    deployment, status, = @app.start_deployment!(user: @user, force: true)
    assert_equal :started, status
    refute deployment.forced?, "force is only 'forced' when it actually overrode a block"
  end

  test "the unique partial index forbids two in-flight deployments per app (DB invariant)" do
    @app.deployments.create!(user: @user) # in_progress (pending)

    assert_raises(ActiveRecord::RecordNotUnique) do
      @app.deployments.create!(user: @user)
    end
  end

  test "a new deployment is allowed once the prior one is no longer in flight" do
    first = @app.deployments.create!(user: @user)
    first.update!(status: "succeeded")

    assert_nothing_raised do
      second = @app.deployments.create!(user: @user)
      assert second.persisted?
    end
  end

  test "log_tail_command for a native app reaches the user journal (XDG_RUNTIME_DIR) and folds stderr" do
    @app.update!(deploy_method: "native")
    cmd = @app.log_tail_command(150)

    assert_includes cmd, "XDG_RUNTIME_DIR=/run/user/$(id -u)", "user journal needs the runtime dir over non-login ssh"
    assert_includes cmd, "journalctl --user -u #{@app.service_name}"
    assert_includes cmd, "-n 150"
    assert_includes cmd, "2>&1", "stderr must be folded in so errors aren't invisible"
  end

  test "log_tail_command for a docker app tails the container" do
    @app.update!(deploy_method: "docker")
    cmd = @app.log_tail_command(50)

    assert_includes cmd, %(docker logs --tail 50 "$cid")
    assert_includes cmd, "label=service="
    assert_includes cmd, "2>&1"
  end

  test "the index is scoped per app — two different apps can each deploy" do
    other = @org.apps.create!(name: "Wise", slug: "wise", server: @server, deploy_method: "kamal",
                              repository_url: "https://github.com/pavelabs/wise.git", branch: "main")
    @app.deployments.create!(user: @user)

    assert_nothing_raised do
      other.deployments.create!(user: @user)
    end
  end

  test "status sync support covers Docker and Kamal only" do
    @app.update!(deploy_method: "kamal")
    assert @app.status_sync_supported?
    assert @app.can_sync_status?

    @app.update!(deploy_method: "docker")
    assert @app.status_sync_supported?
    assert @app.can_sync_status?

    @app.update!(deploy_method: "native")
    assert_not @app.status_sync_supported?
    assert_not @app.can_sync_status?
  end

  test "restart support requires SSH while dashboard restart excludes native" do
    %w[docker kamal].each do |method|
      @app.update!(deploy_method: method)
      assert @app.restart_supported?
      assert @app.dashboard_restart_supported?
    end

    @app.update!(deploy_method: "native")
    assert @app.restart_supported?
    assert_not @app.dashboard_restart_supported?

    @app.update!(server: nil)
    assert_not @app.restart_supported?
    assert_not @app.dashboard_restart_supported?
  end

  test "Kamal container status becomes stale after five minutes" do
    @app.update!(deploy_method: "kamal", last_status_check_at: 6.minutes.ago)
    assert @app.status_stale?
  end
end
