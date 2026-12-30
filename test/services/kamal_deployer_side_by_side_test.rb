require "test_helper"
require "tmpdir"

# The whole deploy of a Kamal app behind host Caddy that starts the new release first.
# The shell plays Kamal from the config the deployer wrote, so a test sees what that
# config leads to.
class KamalDeployerSideBySideTest < ActiveSupport::TestCase
  class KamalShell
    attr_reader :lines

    def initialize(box, checkout, broken: nil)
      @box, @checkout, @broken, @lines = box, checkout, broken, []
    end

    def run(*command, chdir: nil, env: {}, **)
      line = command.join(" ")
      @lines << line
      ok = line.include?(@broken || "no such command") ? false : true
      ok &&= boot(env) if ok && line.match?(/kamal (deploy|rollback)/)
      yield "out" if block_given?
      output = line.include?("kamal config") ? "---\n:absolute_image: registry.example.com/acme/appone:abc\n" : "out"
      LocalShell::Result.new(success: ok, exit_code: ok ? 0 : 1, output:)
    end

    private

    def boot(env)
      config = YAML.load_file(File.join(@checkout, "config/deploy.production.yml"))
      options = config.dig("servers", "web", "options")
      port = options["publish"][/:(\d+):/, 1].to_i
      raise "the base config is told port #{env["CADDY_PUBLISH_PORT"]}" unless env["CADDY_PUBLISH_PORT"] == port.to_s

      old = @box.containers.select(&:running)
      fresh = @box.run("appone-web-new", port)
      return false unless options["health-cmd"].include?(SideBySideRelease::GATE)

      deadline = Time.now + [ config["deploy_timeout"], 5 ].min
      sleep 0.01 until fresh.open || Time.now > deadline
      (fresh.open ? old : [ fresh ]).each { |c| c.running = false }
      fresh.open
    end
  end

  setup do
    @workspace = Dir.mktmpdir("kamal-sbs")
    ENV["KAMAL_WORKSPACE"] = @workspace
    @ssh_root = Dir.mktmpdir("kamal-sbs-ssh")
    ENV["CONDUCTOR_SSH_HOME"] = @ssh_root
    @user = User.create!(email: "ksbs@example.com")
    @org = Organization.create_for(@user, name: "Acme")
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "10.0.0.9", ssh_key: key, ssh_user: "deploy", edge_type: "caddy")
    @app = @org.apps.create!(name: "Appone", slug: "appone", server: @server, deploy_method: "kamal", port: 9080,
                             repository_url: "https://github.com/acme/appone.git", domain: "appone.example.com",
                             migrate_command: "bin/rails db:migrate", start_before_stop: true)
    @deployment = @app.deployments.create!(user: @user)
    @checkout = File.join(@workspace, "appone")
    FileUtils.mkdir_p(File.join(@checkout, "config"))
    File.write(File.join(@checkout, "config/deploy.yml"), "servers:\n  web:\n    proxy: false\n")
    @box = FakeCaddyBox.new("appone.example.com" => "127.0.0.1:9080", "www.appone.example.com" => "127.0.0.1:9080")
    @box.run("appone-web-old", 9080)
  end

  teardown do
    ENV.delete("KAMAL_WORKSPACE")
    ENV.delete("CONDUCTOR_SSH_HOME")
    [ @workspace, @ssh_root ].each { |dir| FileUtils.remove_entry(dir) if Dir.exist?(dir) }
  end

  def deployer(broken: nil)
    @shell = KamalShell.new(@box, @checkout, broken:)
    KamalDeployer.new(@app, @deployment, shell: @shell, ssh: @box)
  end

  def running = @box.containers.select(&:running).map(&:port)
  def nth(text) = @shell.lines.index { |line| line.include?(text) }

  test "two deploys in a row never leave visitors without a release" do
    deployer.deploy!
    first = @app.reload.port

    assert_equal "succeeded", @deployment.reload.status, @deployment.log
    assert_equal [ first ], running
    assert_equal [ first ], @box.visitors_on.values.uniq
    refute_equal 9080, first
    refute nth("kamal app stop"), "the old release was stopped before the new one served"
    assert_operator nth("docker run"), :<, nth("kamal deploy"), "both releases serve, so the schema comes first"

    @deployment = @app.deployments.create!(user: @user)
    deployer.deploy!
    assert_equal "succeeded", @deployment.reload.status, @deployment.log
    assert_equal [ @app.reload.port ], running
    assert_equal [ @app.port ], @box.visitors_on.values.uniq
    refute_equal first, @app.port
  end

  test "a rollback is side by side as well" do
    deployer.rollback!("abc1234")

    assert_equal "succeeded", @deployment.reload.status, @deployment.log
    assert_equal [ @app.reload.port ], running
    assert_equal [ @app.port ], @box.visitors_on.values.uniq
  end

  test "a failed migration or build starts nothing and moves nobody" do
    [ "docker run", "kamal build" ].each do |broken|
      @deployment = @app.deployments.create!(user: @user) unless @deployment.pending?
      deployer(broken:).deploy!

      assert_equal "failed", @deployment.reload.status
      assert_equal [ 9080 ], running
      assert_equal [ 9080 ], @box.visitors_on.values.uniq
    end
  end

  test "a release that visitors cannot reach fails with that reason, and the old one serves" do
    @box.edge_broken_for = @app.candidate_ports.first
    deployer.deploy!

    assert_equal "failed", @deployment.reload.status
    assert_match(/did not reach it through Caddy/, @deployment.failure_reason)
    assert_equal [ 9080 ], running
    assert_equal [ 9080 ], @box.visitors_on.values.uniq
    refute nth("kamal app boot"), "nothing was stopped, so there is nothing to bring back"
  end

  test "an app that cannot do it is refused before anything is built" do
    @app.update!(maintenance_mode: true)
    deployer.deploy!

    assert_equal "failed", @deployment.reload.status
    assert_nil nth("kamal build")
    assert_equal [ 9080 ], running
  end

  test "the setting needs Kamal and, for an app that migrates, a migration command" do
    refute @app.update(migrate_command: "")
    assert @app.reload.update(migrates: false, migrate_command: "")
    docker = @org.apps.build(name: "D", slug: "d", server: @server, deploy_method: "docker", start_before_stop: true)
    refute docker.valid?
    assert docker.errors.key?(:start_before_stop)
  end
end
