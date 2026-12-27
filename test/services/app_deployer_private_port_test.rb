require "test_helper"

# A docker app with no domain has no edge, so nothing outside the box should
# reach it. Docker's own iptables rules sit ahead of ufw, so publishing on every
# interface would expose it to the internet regardless of the firewall.
class AppDeployerPrivatePortTest < ActiveSupport::TestCase
  class FakeSsh
    attr_reader :commands
    def initialize = @commands = []
    def execute(cmd) = (@commands << cmd; true)
    def execute_with_status(cmd) = (@commands << cmd; { success: true, stdout: "cid1\n", output: "cid1\n", stderr: "" })
    def output = "cid1\n"
    def success? = true
    def error = nil
  end

  setup do
    @org = Organization.create!(name: "Acme")
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.1")
  end

  def docker_run_for(domain:, port:)
    app = @org.apps.create!(name: "Svc #{SecureRandom.hex(2)}", server: @server, deploy_method: "docker",
                            port: port, domain: domain, repository_url: "https://github.com/x/y.git")
    deployer = AppDeployer.new(app, app.deployments.create!(status: "deploying", commit_sha: "abc1234def5678"))
    ssh = FakeSsh.new
    deployer.stub(:ssh, ssh) { deployer.send(:start_container) }
    ssh.commands.find { |c| c.start_with?("docker run") }
  end

  test "an app with a domain keeps its published port" do
    assert_includes docker_run_for(domain: "shop.example.com", port: 9100), "-p 9100:3000"
  end

  test "an app with no domain binds its port to loopback only" do
    run = docker_run_for(domain: nil, port: 9101)

    assert_includes run, "-p 127.0.0.1:9101:3000"
    refute_match(/-p 9101:/, run)
  end

  test "a rollback publishes the same way as a deploy" do
    app = @org.apps.create!(name: "Quiet", server: @server, deploy_method: "docker", port: 9102,
                            repository_url: "https://github.com/x/y.git")
    rollback = DockerRollback.new(app, app.deployments.create!(status: "deploying"), ssh: FakeSsh.new)
    run = rollback.send(:run_command, "abc1234def56")

    assert_includes run, "-p 127.0.0.1:9102:3000"
    refute_match(/-p 9102:/, run)
  end

  test "an app with no domain and no port publishes nothing" do
    refute_includes docker_run_for(domain: nil, port: nil), " -p "
  end

  test "a private app with no port is health-checked on its container IP, not skipped" do
    app = @org.apps.create!(name: "Hidden", server: @server, deploy_method: "docker", port: nil,
                            health_check_path: "/up", repository_url: "https://github.com/x/y.git")
    deployer = AppDeployer.new(app, app.deployments.create!(status: "deploying", commit_sha: "abc1234def5678"))
    commands = []
    ssh = Object.new
    ssh.define_singleton_method(:execute) do |cmd|
      commands << cmd
      @o = if cmd.include?("docker inspect") then "172.18.0.9 \n"
           elsif cmd.include?("curl") then "healthy\n"
           else "" end
      true
    end
    ssh.define_singleton_method(:output) { @o }
    ssh.define_singleton_method(:execute_with_status) { |cmd| execute(cmd); { success: true, output: @o, stderr: "" } }
    deployer.stub(:ssh, ssh) do
      deployer.stub(:sleep, nil) { assert deployer.send(:health_check) }
    end

    assert commands.any? { |c| c.include?("curl") && c.include?("172.18.0.9:3000/up") }
  end
end
