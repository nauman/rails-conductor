require "test_helper"
require "tmpdir"

# The first deploy of a new Kamal app on a server where Caddy is the edge: nothing is
# on record for the server, the app has its own database, and its repository knows
# nothing about Caddy. Everything it needs is what Conductor generates.
class FirstKamalDeployTest < ActiveSupport::TestCase
  class Shell
    attr_reader :runs

    def initialize = @runs = []

    def run(*command, chdir: nil, env: {}, **)
      @runs << { line: command.join(" "), env: env }
      yield "out" if block_given?
      LocalShell::Result.new(success: true, exit_code: 0, output: "out")
    end

    def kamal(verb) = @runs.find { |run| run[:line].match?(/kamal #{verb}/) }
  end

  class Ssh
    def execute_with_status(*) = { success: true, exit_code: 0, output: "", stdout: "", stderr: "" }
  end

  setup do
    @workspace = Dir.mktmpdir("first-deploy")
    @ssh_root = Dir.mktmpdir("first-deploy-ssh")
    ENV["KAMAL_WORKSPACE"] = @workspace
    ENV["CONDUCTOR_SSH_HOME"] = @ssh_root
    user = User.create!(email: "first@example.com")
    @org = Organization.create_for(user, name: "Acme")
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "10.0.0.9", ssh_key: key,
                                   ssh_user: "deploy", edge_type: "caddy", edge_checked_at: Time.current)
    @app = @org.apps.create!(name: "Appone", slug: "appone", server: @server, deploy_method: "kamal", port: 9080,
                             build_venue: "target", repository_url: "https://github.com/acme/appone.git")
    @app.env_variables.create!(key: "SECRET_KEY_BASE", value: "skb", secret: true)
    cluster = @org.database_clusters.create!(server: @server, name: @app.dedicated_db_container_name,
                                             container_name: @app.dedicated_db_container_name,
                                             admin_username: "conductor", admin_password: "x", port: 5432)
    cluster.databases.create!(organization: @org, app: @app, name: "appone", username: "appone", password: "pw", status: "active")
    @address = "postgres://appone:pw@#{@app.dedicated_db_container_name}:5432/appone"
    @deployment = @app.deployments.create!(user: user)
    @checkout = File.join(@workspace, "appone")
    write("config/deploy.yml", "service: appone\nenv:\n  secret:\n    - SECRET_KEY_BASE\n")
    @shell = Shell.new
  end

  teardown do
    ENV.delete("KAMAL_WORKSPACE")
    ENV.delete("CONDUCTOR_SSH_HOME")
    [ @workspace, @ssh_root ].each { |dir| FileUtils.remove_entry(dir) if Dir.exist?(dir) }
  end

  def write(path, content)
    full = File.join(@checkout, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
  end

  def deploy! = KamalDeployer.new(@app, @deployment, shell: @shell, ssh: Ssh.new).deploy!

  # The secrets file as Kamal reads it: pointers, filled in from the environment it was given.
  def resolved_secret(key, env)
    file = File.join(@checkout, ".kamal/secrets.production")
    run_shell(". #{file}; printf %s \"$#{key}\"", env: { key => nil }.merge(env.transform_values { |v| v&.to_s })).first
  end

  test "the database address Conductor derived reaches the container" do
    assert @app.self_describing?
    deploy!

    run = @shell.kamal("deploy")
    assert run, @deployment.reload.log
    assert_equal @address, resolved_secret("DATABASE_URL", run[:env])
  end

  test "an address the operator set is the one that is used" do
    @app.env_variables.create!(key: "DATABASE_URL", value: "postgres://elsewhere/db", secret: true)
    deploy!

    assert_equal "postgres://elsewhere/db", resolved_secret("DATABASE_URL", @shell.kamal("deploy")[:env])
  end

  test "the operations harness resolves the same address" do
    deploy!
    ops = KamalOps.new(@app, shell: Shell.new)

    assert_equal @address, resolved_secret("DATABASE_URL", ops.send(:ops_env, nil, nil))
  end

  test "the generated config is what turns the proxy off, so the repository need not" do
    deploy!

    assert @shell.kamal("deploy"), @deployment.reload.log
    assert_equal false, YAML.load_file(File.join(@checkout, "config/deploy.production.yml")).dig("servers", "web", "proxy")
  end

  test "an app that brings its own config is still refused, before its server is touched" do
    @app.stub(:self_describing?, false) { deploy! }

    assert_equal "failed", @deployment.reload.status
    assert_match(/kamal-proxy must be OFF/, @deployment.log)
    assert_nil @shell.kamal("build")
  end

  test "a build that nothing can do is refused, and one that a remote builder does is not" do
    @app.update!(build_venue: "control")
    write("config/deploy.yml", "service: appone\nbuilder:\n  remote: # none\n  arch: amd64\n")
    ControlMachine.stub(:builds_images?, false) do
      deploy!
      assert_match(/no Docker to build with/, @deployment.reload.log)
      assert_nil @shell.kamal("deploy")

      write("config/deploy.yml", "service: appone\nbuilder:\n  remote: ssh://deploy@builder\n")
      @deployment = @app.deployments.create!(user: @deployment.user)
      deploy!
      assert @shell.kamal("deploy"), @deployment.reload.log

      # The next one finds the overlay that this one wrote, which names no builder.
      assert_path_exists File.join(@checkout, "config/deploy.production.yml")
      @shell.runs.clear
      @deployment = @app.deployments.create!(user: @deployment.user)
      deploy!
      assert @shell.kamal("deploy"), @deployment.reload.log
    end
  end

  test "a remote builder is found however deploy.yml writes it" do
    named = ->(yaml) { write("config/deploy.yml", yaml); KamalDeployer.new(@app, @deployment, shell: @shell, ssh: Ssh.new).send(:remote_builder) }

    assert_equal "ssh://deploy@builder", named.("builder:\n  remote: ssh://deploy@builder # fast\n")
    assert_equal "ssh://deploy@builder", named.("builder: { arch: amd64, remote: ssh://deploy@builder }\n")
    assert_equal "ssh://deploy@builder", named.("builder: {\"remote\": \"ssh://deploy@builder\", arch: amd64}\n")
    assert_nil named.("builder:\n  # remote: ssh://deploy@builder\n  arch: amd64\n")
    assert_nil named.("builder: { arch: amd64 } # or { remote: ssh://deploy@builder }\n")
    assert_nil named.("builder:\n  remote:\n  arch: amd64\n")
    assert_nil named.("builder:\n  remote: false\n")
  end

  test "a transfer off a server that is down builds on the one it goes to, with that one's database" do
    box = @org.servers.create!(name: "box-b", status: "online", ip_address: "10.0.0.10", ssh_key: @server.ssh_key,
                               ssh_user: "deploy", edge_type: "caddy", edge_checked_at: Time.current)
    copy = @org.database_clusters.create!(server: box, name: "#{@app.dedicated_db_container_name}-b",
                                          container_name: @app.dedicated_db_container_name,
                                          admin_username: "conductor", admin_password: "x", port: 5432)
    copy.databases.create!(organization: @org, app: @app, name: "appone", username: "appone", password: "moved", status: "active")
    @server.update!(status: "offline")
    @app.reload

    KamalDeployer.new(@app, @deployment, shell: @shell, ssh: Ssh.new, target_server: box).deploy!

    run = @shell.kamal("deploy")
    assert run, @deployment.reload.log
    assert_includes run[:env]["DOCKER_HOST"], "10.0.0.10"
    assert_includes resolved_secret("DATABASE_URL", run[:env]), "appone:moved@"
  end

  test "a missing secret stops the deploy and an empty value is an answer" do
    write("config/deploy.yml", "env:\n  secret:\n    - SECRET_KEY_BASE\n    - STAGING_LOGIN\n")
    deploy!
    assert_match(/Missing required env var\(s\): STAGING_LOGIN.*empty value/, @deployment.reload.log)
    assert_nil @shell.kamal("deploy")

    @app.env_variables.create!(key: "STAGING_LOGIN", value: "", secret: true)
    @app.reload
    @deployment = @app.deployments.create!(user: @deployment.user)
    deploy!
    assert @shell.kamal("deploy"), @deployment.reload.log
  end

  test "a server nobody has looked at is looked at before the config is written" do
    @server.update_columns(edge_type: nil, edge_checked_at: nil)
    @app.reload
    looks = SshConnection.stub(:new, ->(*, **) { Probe.new }) { deploy! }

    assert_equal "caddy", @server.reload.edge_type, looks.inspect
    assert_match(/Web server on fleet: Caddy/, @deployment.reload.log)
    assert_equal false, YAML.load_file(File.join(@checkout, "config/deploy.production.yml")).dig("servers", "web", "proxy")
  end

  test "with apps already there, the deploy says what it saw and changes nothing" do
    @server.update_columns(edge_type: nil, edge_checked_at: nil)
    live = @org.apps.create!(name: "live", slug: "live", server: @server, deploy_method: "docker")
    live.deployments.create!(user: @deployment.user, status: "succeeded", completed_at: 1.day.ago)
    @app.reload
    SshConnection.stub(:new, ->(*, **) { Probe.new }) { deploy! }

    assert_nil @server.reload.edge_type
    assert_match(/looks like it runs behind Host Caddy.*Test connection/, @deployment.reload.log)
  end

  test "an earlier deploy of the same app that failed also leaves the record alone" do
    @server.update_columns(edge_type: nil, edge_checked_at: nil)
    @app.deployments.create!(user: @deployment.user, status: "failed", completed_at: 1.hour.ago)
    @app.reload
    SshConnection.stub(:new, ->(*, **) { Probe.new }) { deploy! }

    assert_nil @server.reload.edge_type
    assert_match(/looks like it runs behind Host Caddy/, @deployment.reload.log)
  end

  test "a deploy that is run again leaves the record alone, since its release may be running" do
    @server.update_columns(edge_type: nil, edge_checked_at: nil)
    @deployment.update_columns(status: "deploying", started_at: 5.minutes.ago)
    @app.reload
    SshConnection.stub(:new, ->(*, **) { Probe.new }) { deploy! }

    assert_nil @server.reload.edge_type
  end

  test "another app's deploy that is run again also keeps the record alone" do
    @server.update_columns(edge_type: nil, edge_checked_at: nil)
    other = @org.apps.create!(name: "other", slug: "other", server: @server, deploy_method: "kamal")
    other.deployments.create!(user: @deployment.user, status: "deploying", started_at: 5.minutes.ago).start!
    @app.reload
    SshConnection.stub(:new, ->(*, **) { Probe.new }) { deploy! }

    assert_nil @server.reload.edge_type
  end

  test "two first deploys at once both see the web server" do
    @server.update_columns(edge_type: nil, edge_checked_at: nil)
    other = @org.apps.create!(name: "other", slug: "other", server: @server, deploy_method: "kamal")
    other.deployments.create!(user: @deployment.user, status: "building", started_at: Time.current)
    @app.reload
    SshConnection.stub(:new, ->(*, **) { Probe.new }) { deploy! }

    assert_equal "caddy", @server.reload.edge_type
  end

  class Probe
    def execute(*) = "KAMAL_PROXY:\nKAMAL_PROXY_STATE:none\nCADDY:yes\nCADDY_ON_HOST:yes\nCADDY_LISTENS:1\nCADDY_ADMIN:200\nPORT80:1\nPORT443:1\n"
    def execute_with_status(*) = { success: true, exit_code: 0, output: "", stdout: "", stderr: "" }
    def success? = true
    def error = nil
  end
end
