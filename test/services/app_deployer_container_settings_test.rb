require "test_helper"

# A docker app that is not built from a repository, keeps files, or has limits.
class AppDeployerContainerSettingsTest < ActiveSupport::TestCase
  IMAGE_ID = "sha256:#{'ab12' * 16}".freeze

  # Answers like a server where everything works; `fails` names what does not.
  class FakeSsh
    attr_reader :commands, :output, :error

    def initialize(fails: nil)
      @commands = []
      @fails = fails
    end

    def execute_with_status(command)
      @commands << command
      ok = @fails.nil? || !command.match?(@fails)
      @output = answer(command)
      { success: ok, exit_code: ok ? 0 : 1, stdout: @output, stderr: "", output: @output }
    end

    def execute_stream(command)
      yield :stdout, "Digest: sha256:#{'cd34' * 16}\n" if command.start_with?("docker pull")
      yield :stdout, "one\ntwo\nthr"
      yield :stderr, "ee\nlast without newline"
      execute_with_status(command)
    end

    def upload_content(*, **) = true

    private

    def answer(command)
      return "#{IMAGE_ID}\n" if command.include?("docker image inspect")
      return "healthy\n" if command.include?("curl")

      "cid1\n"
    end
  end

  setup do
    @org = Organization.create!(name: "Acme")
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.1", ssh_key: key)
  end

  def make_app(**attributes)
    @org.apps.create!({ name: "Shop", server: @server, deploy_method: "docker", port: 9101 }.merge(attributes))
  end

  def deploy(app, ssh = FakeSsh.new, commit_sha: nil)
    deployment = app.deployments.create!(status: "pending", commit_sha: commit_sha)
    deployer = AppDeployer.new(app, deployment)
    deployer.instance_variable_set(:@ssh, ssh)
    deployer.stub(:sleep, nil) { deployer.deploy! }
    [ deployment.reload, ssh.commands, deployer ]
  end

  test "a published image is pulled and run, with no repository" do
    app = make_app(source_image: "ghcr.io/acme/shop:v1.2.0")
    assert_equal "other", app.app_type, "somebody else's image is not taken for a Rails app"
    assert app.deployable?
    assert_includes App.deployable, app

    deployment, commands, = deploy(app)

    assert_equal "succeeded", deployment.status, deployment.log
    assert_equal "ab12ab12ab12", deployment.release_version
    assert_includes commands, "docker pull ghcr.io/acme/shop:v1.2.0"
    assert_includes commands, "docker tag #{IMAGE_ID} conductor/shop:ab12ab12ab12"
    assert_match(/conductor\/shop:ab12ab12ab12\z/, commands.find { |c| c.start_with?("docker run -d") })
    assert commands.none? { |c| c.match?(/git |docker build|bin\/rails/) }, commands.join("\n")
  end

  # A push to a repository the app no longer builds from is not this app's release.
  test "a published image's release is the image, whatever commit the deploy was started with" do
    deployment, = deploy(make_app(source_image: "shop:1"), commit_sha: "f" * 40)
    assert_equal [ "ab12ab12ab12", nil ], [ deployment.release_version, deployment.commit_sha ]
  end

  test "an image that cannot be pulled fails before the running container is touched" do
    deployment, commands, deployer = deploy(make_app(source_image: "shop:1"), FakeSsh.new(fails: /docker pull/))

    assert_equal "failed", deployment.status
    assert_match(/Could not pull shop:1 on box/, deployer.error)
    assert commands.none? { |c| c.match?(/docker (stop|rm|run)/) }
  end

  test "every container of the app gets its storage and limits" do
    app = make_app(source_image: "shop:1", migrate_command: "bin/migrate", volumes: [ "uploads:/uploads", "db-data:/data" ],
                   memory_limit: "2GB", cpu_limit: 1.5, pids_limit: 512)
    expected = "-v app-#{app.id}-vol-uploads:/uploads -v app-#{app.id}-vol-db-data:/data --memory 2g --cpus 1.5 --pids-limit 512"
    refute_equal app.dedicated_db_volume, app.docker_volume_name("db-data"), "an app must not be able to mount its database's files"

    _, commands, = deploy(app)
    runs = commands.grep(/\Adocker run/)
    assert_equal 2, runs.size, "the migration and the release"
    runs.each { |run| assert_includes run, expected }

    rollback = DockerRollback.new(app, app.deployments.create!(status: "pending"), ssh: FakeSsh.new)
    assert_includes rollback.send(:run_command, "ab12ab12ab12"), expected

    @server.update!(edge_type: "caddy")
    app.update_columns(domain: "shop.example.com")
    deployer = AppDeployer.new(app.reload, app.deployments.last)
    ssh = FakeSsh.new
    deployer.instance_variable_set(:@ssh, ssh)
    deployer.stub(:resolve_serving_container, nil) { deployer.stub(:candidate_placement, []) { deployer.send(:start_candidate) } }
    assert_includes ssh.commands.find { |c| c.start_with?("docker run") }, expected
  end

  # Docker refuses more CPUs than the server has, and says so only when asked to create.
  test "limits the server refuses stop nothing, on a deploy and on a rollback" do
    app = make_app(source_image: "shop:1", cpu_limit: 64)
    deployment, commands, = deploy(app, FakeSsh.new(fails: /docker create/))
    assert_equal "failed", deployment.status
    assert commands.none? { |c| c.match?(/docker (stop|run)/) }, commands.join("\n")

    ssh = FakeSsh.new(fails: /docker create/)
    rollback = DockerRollback.new(app, app.deployments.create!(status: "pending"), ssh: ssh)
    refute rollback.send(:swap_to!, "ab12ab12ab12")
    assert ssh.commands.none? { |c| c.match?(/docker (stop|rm "|run)/) && !c.include?("docker create") }, ssh.commands.join("\n")
  end

  test "the question leaves no container behind, and passes on Docker's refusal" do
    probe = make_app(source_image: "shop:1", cpu_limit: 2, volumes: [ "data:/data" ]).container_flags_probe("shop:x")
    in_a_sandbox do |dir|
      File.write("#{dir}/docker", %(#!/bin/sh\necho "$*" >> #{dir}/log\n[ "$1" = create ] && echo cid9; exit 0\n))
      File.chmod(0o755, "#{dir}/docker")
      assert_equal 0, run_shell(probe, env: { "PATH" => dir }).last
      assert_match(/\Acreate -v app-\d+-vol-data:\/data --cpus 2.0 shop:x\nrm -v cid9\n\z/, File.read("#{dir}/log"))
      File.write("#{dir}/docker", "#!/bin/sh\nexit 125\n")
      assert_equal 125, run_shell(probe, env: { "PATH" => dir }).last
    end
  end

  test "an app without them runs exactly as before" do
    app = make_app(repository_url: "https://github.com/x/y.git")
    assert_empty app.container_flags
    assert_nil app.container_flags_probe("shop:x")
  end

  test "a build's output reaches the log whole, and before the build ends" do
    app = make_app(repository_url: "https://github.com/x/y.git", app_type: "other")
    deployment = app.deployments.create!(status: "pending")
    deployer = AppDeployer.new(app, deployment)
    deployer.instance_variable_set(:@ssh, FakeSsh.new)
    during = nil
    ssh = deployer.ssh
    ssh.define_singleton_method(:execute_with_status) { |c| during = deployment.reload.log if c == "slow"; super(c) }

    silence_warnings { AppDeployer.const_set(:STREAM_EVERY, 0) }
    assert deployer.send(:run_streamed, "slow")
    assert_match(/one\ntwo$/, during)
    assert_match(/one\ntwo\n.*three\n.*last without newline\n\z/, deployment.reload.log)
  ensure
    silence_warnings { AppDeployer.const_set(:STREAM_EVERY, 3) }
  end

  test "a connection that cannot be opened is a failed step, not a crash" do
    app = make_app(source_image: "shop:1")
    deployer = AppDeployer.new(app, app.deployments.create!(status: "pending"))
    deployer.instance_variable_set(:@ssh, Struct.new(:error) { def execute_stream(_) = nil }.new("No SSH key configured"))
    refute deployer.send(:run_streamed, "docker pull shop:1")
    assert_match(/FAILED \(No SSH key configured\)/, deployer.deployment.reload.log)
  end

  # The checkout step, run for real against repositories on this disk.
  class LocalSsh
    attr_reader :output
    def error = nil

    def execute_with_status(command)
      out, err, status = Open3.capture3({ "GIT_CONFIG_GLOBAL" => "/dev/null" }, "/bin/sh", "-c", command)
      @output = out.presence || err.presence
      { success: status.success?, exit_code: status.exitstatus, stdout: out, stderr: err, output: @output }
    end
  end

  def git(dir, command)
    out, status = Open3.capture2e("cd #{dir} && git -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false #{command}")
    assert status.success?, out
    out.strip
  end

  def checkout(app, dir, commit_sha: nil)
    deployment = app.deployments.create!(status: "failed", commit_sha: commit_sha)
    deployer = AppDeployer.new(app, deployment)
    deployer.instance_variable_set(:@ssh, LocalSsh.new)
    deployer.stub(:app_dir, "#{dir}/app") { deployer.stub(:repository_url, "#{dir}/origin") { [ deployer.send(:clone_or_pull_repo), deployer ] } }
  end

  test "the branch setting may be a tag, on the first deploy and on every later one" do
    in_a_sandbox do |dir|
      FileUtils.mkdir_p("#{dir}/origin")
      git("#{dir}/origin", "init -q -b main")
      git("#{dir}/origin", "commit -q --allow-empty -m one")
      git("#{dir}/origin", "tag v1")
      first = git("#{dir}/origin", "rev-parse HEAD")
      app = make_app(repository_url: "https://github.com/x/y.git", branch: "v1")

      2.times do
        ok, deployer = checkout(app, dir)
        assert ok, deployer.deployment.reload.log
        assert_equal first, deployer.deployment.commit_sha
      end

      git("#{dir}/origin", "commit -q --allow-empty -m two")
      second = git("#{dir}/origin", "rev-parse HEAD")
      git("#{dir}/origin", "tag -f v1")
      assert_equal second, checkout(app, dir).last.deployment.commit_sha, "a tag that moved is followed"

      app.update!(branch: "main")
      git("#{dir}/origin", "commit -q --allow-empty -m three")
      assert_equal git("#{dir}/origin", "rev-parse HEAD"), checkout(app, dir).last.deployment.commit_sha
      assert checkout(app, dir, commit_sha: first).first
      assert_equal first, git("#{dir}/app", "rev-parse HEAD")

      app.update!(branch: "no-such-name")
      refute checkout(app, dir).first
      assert_equal first, git("#{dir}/app", "rev-parse HEAD"), "a name that is not there leaves the checkout alone"

      git("#{dir}/origin", "branch gone")
      %w[v1 gone].each do |name|
        app.update!(branch: name)
        assert checkout(app, dir).first
        git("#{dir}/origin", name == "v1" ? "tag -d v1" : "branch -D gone")
        refute checkout(app, dir).first, "#{name} was deleted there, and must not go on deploying from here"
      end
    end
  end

  test "an app given another repository deploys that one" do
    in_a_sandbox do |dir|
      %w[origin other].each do |name|
        FileUtils.mkdir_p("#{dir}/#{name}")
        git("#{dir}/#{name}", "init -q -b main")
        git("#{dir}/#{name}", "commit -q --allow-empty -m #{name}")
      end
      app = make_app(repository_url: "https://github.com/x/y.git")
      assert checkout(app, dir).first
      File.rename("#{dir}/origin", "#{dir}/first")
      File.rename("#{dir}/other", "#{dir}/origin")
      git("#{dir}/app", "remote set-url origin #{dir}/first")

      ok, deployer = checkout(app, dir)
      assert ok, deployer.deployment.reload.log
      assert_equal git("#{dir}/origin", "rev-parse HEAD"), deployer.deployment.commit_sha
      refute_match(/set-url/, deployer.deployment.reload.log, "an address may carry a login")
    end
  end

  test "the image that runs is the one this deploy pulled, whatever its name means by then" do
    digest = "sha256:#{'cd34' * 16}"
    { "registry.example:5000/acme/shop:v1" => "registry.example:5000/acme/shop", "shop@#{digest}" => "shop", "shop:1" => "shop" }.each do |source, repo|
      ssh = FakeSsh.new
      ssh.define_singleton_method(:execute_stream) do |command, &block|
        block.call(:stdout, "v1: Pulling from acme/shop\nDigest: #{digest[0, 20]}")
        block.call(:stdout, "#{digest[20..]}\nStatus: Downloaded\n")
        execute_with_status(command)
      end
      _, commands, = deploy(make_app(name: source.parameterize, source_image: source), ssh)
      assert_includes commands, "docker image inspect -f '{{.Id}}' #{Shellwords.escape("#{repo}@#{digest}")}"
    end
  end

  test "an image nobody can identify is not deployed, unless its digest was given" do
    { "shop:1" => "failed", "shop@sha256:#{'cd34' * 16}" => "succeeded" }.each do |source, status|
      ssh = FakeSsh.new
      ssh.define_singleton_method(:execute_stream) { |command, &| execute_with_status(command) }
      deployment, commands, = deploy(make_app(name: source.first(6).parameterize, source_image: source), ssh)
      assert_equal status, deployment.status, deployment.log
      assert commands.none? { |c| c.match?(/docker (stop|rm|run)/) }, commands.join("\n") if status == "failed"
    end
  end

  test "a server that does not answer is not taken for one without a checkout" do
    app = make_app(repository_url: "https://github.com/x/y.git")
    ssh = FakeSsh.new(fails: /test -d/)
    deployer = AppDeployer.new(app, app.deployments.create!(status: "pending"))
    deployer.instance_variable_set(:@ssh, ssh)
    refute deployer.send(:clone_or_pull_repo)
    assert ssh.commands.none? { |c| c.include?("rm -rf") }
  end

  # An app is deployed again to take a new setting. That is not a new release.
  test "the same release many times over leaves the one before it to go back to" do
    app = make_app(source_image: "shop:1")
    app.deployments.create!(status: "succeeded", deploy_method: "docker", release_version: "aaaaaaaaaaaa", created_at: 2.days.ago)
    (AppDeployer::RETAINED_RELEASES + 1).times { app.deployments.create!(status: "succeeded", deploy_method: "docker", release_version: "bbbbbbbbbbbb") }
    assert_equal %w[bbbbbbbbbbbb aaaaaaaaaaaa], Deployment.rollback_releases(app).map(&:release_version)
    assert_equal "aaaaaaaaaaaa", RollbackAppTool.new(user: nil).send(:target_deployment, app, nil).release_version

    row = { app_id: app.id, status: "succeeded", deploy_method: "docker", release_version: "bbbbbbbbbbbb" }
    Deployment.insert_all!((1..220).map { |n| row.merge(app_sequence: 1000 + n) })
    assert_equal %w[bbbbbbbbbbbb aaaaaaaaaaaa], Deployment.rollback_releases(app).map(&:release_version), "however many times over"

    _, commands, = deploy(app)
    assert_match(/aaaaaaaaaaaa/, commands.find { |c| c.include?("docker rmi") })
  end

  # Reading a commit off an app that has moved on to an image named its live container
  # as a leftover, with "docker stop" as the remedy.
  test "the recorded release is what the last deploy ran, through every change of source" do
    app = make_app(repository_url: "https://github.com/x/y.git")
    add = ->(**row) { app.deployments.create!(status: "succeeded", deploy_method: "docker", **row) }
    sha = "c" * 40
    assert_nil app.recorded_release
    add.call(commit_sha: sha, release_version: sha.first(12))
    assert_equal sha, app.recorded_release
    app.update!(source_image: "shop:1")
    assert_equal sha, app.recorded_release, "the image is set and not deployed yet"
    add.call(release_version: "ab12ab12ab12")
    assert_equal "ab12ab12ab12", app.recorded_release
    app.update!(source_image: nil)
    assert_equal "ab12ab12ab12", app.recorded_release
    add.call(kind: "ci", commit_sha: sha, release_version: "v42")
    assert_equal sha, app.recorded_release, "a CI report may name its release its own way; the container carries the commit"
    app.deployments.last.destroy!
    assert_equal "ab12ab12ab12", ResidueDetector.allocate.tap { |d| d.instance_variable_set(:@app, app) }.send(:current_release)
  end

  test "a folder of somebody's own files is not deleted to make room for a checkout" do
    in_a_sandbox(files: { "app/.env" => "SECRET=1" }) do |dir|
      ok, deployer = checkout(make_app(repository_url: "https://github.com/x/y.git"), dir)
      refute ok
      assert_match(/is not a checkout Conductor made.*move that folder away/m, deployer.error)
      assert_equal "SECRET=1", File.read("#{dir}/app/.env")

      File.chmod(0o300, "#{dir}/app")
      refute checkout(make_app(name: "Unreadable", repository_url: "https://github.com/x/y.git"), dir).first
      File.chmod(0o700, "#{dir}/app")
      assert_equal "SECRET=1", File.read("#{dir}/app/.env"), "a folder that cannot be listed is not an empty one"
    end
  end
end
