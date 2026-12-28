require "test_helper"

# HardenServer: the Hatchbox-style provision-&-harden orchestration. The critical
# invariant under test is NO LOCKOUT — root is only surrendered (SSH hardening +
# ssh_user flip) after a live deploy+sudo check passes. The SSH seams are faked so
# these run offline and assert ordering, gating, and idempotent re-runs.
class HardenServerTest < ActiveSupport::TestCase
  # Records every script it runs; returns success (or a scripted failure per step).
  class FakeSsh
    attr_reader :commands
    def initialize(succeed: true, fail_on: nil, output: "")
      @commands = []; @succeed = succeed; @fail_on = fail_on; @output = output
    end

    def execute_with_status(cmd)
      @commands << cmd
      ok = @succeed && !(@fail_on && cmd.include?(@fail_on))
      out = ok ? identity_aware_output(cmd) : ""
      { success: ok, output: ok ? out : "boom", stdout: out, stderr: ok ? "" : "boom", exit_code: ok ? 0 : 1 }
    end

    # Identity verification restricts the connection to the stored key, so a
    # verification cannot pass on the operator's credential. The seam has to exist
    # on the double or the fake proves something the real thing does not.
    def with_only_stored_key
      yield self
    end

    private

    # ServerIdentity reads these markers to tell "added" from "already there", and
    # its probe from either.
    def identity_aware_output(cmd)
      return "CONDUCTOR_IDENTITY_OK\n" if cmd.include?("CONDUCTOR_IDENTITY_OK")
      return "CONDUCTOR_KEY_ADDED\n" if cmd.include?("authorized_keys") && cmd.include?("grep -qF")

      @output
    end
  end

  FakeAudit = Struct.new(:status) do
    def audit = Struct.new(:ok?, :status, :checks).new(true, status, [])
  end

  setup do
    user = User.create!(email: "harden@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.1",
                                   ssh_key: @key, ssh_user: "root", edge_type: "kamal_proxy")
  end

  def harden(root:, deploy:, auditor: FakeAudit.new(:secure))
    HardenServer.new(@server, root_ssh: root, deploy_ssh: deploy, auditor: auditor).call
  end

  test "happy path provisions, hardens, flips ssh_user to deploy, and returns the audit grade" do
    root = FakeSsh.new
    result = harden(root: root, deploy: FakeSsh.new(output: "DEPLOY_SUDO_OK"))

    assert result.ok?, result.error
    assert_equal :secure, result.audit_status
    assert_equal "deploy", @server.reload.ssh_user, "Conductor now manages the box as deploy"
    names = result.steps.map { |s| s[:step] }
    # No `identity` step: installing Conductor's key during hardening adds a failure
    # mode to a sequence of non-transactional mutations whose LATER steps can break
    # access on their own (an existing UFW deny rule, an auth method SSH_HARDEN
    # removes). Verifying before the last mutation does not prove access survives it,
    # so the install is a separate, recoverable operator action.
    assert_equal %w[provision verify_deploy_sudo grant_sudo_wrappers firewall close_db ssh_harden], names
  end

  # The OpenSSH ufw profile only covers 22. Enabling ufw on a box that listens
  # elsewhere cuts every later connection — including the identity verification and
  # including root, so leaving root enabled does not rescue it.
  test "the firewall allows the server's actual ssh port, not just the OpenSSH profile" do
    @server.update!(ssh_port: 2222)
    root = FakeSsh.new
    HardenServer.new(@server, root_ssh: root, deploy_ssh: FakeSsh.new(output: "DEPLOY_SUDO_OK"),
                     auditor: FakeAudit.new(:secure)).call

    firewall = root.commands.find { |c| c.include?("ufw allow") }
    assert_includes firewall, "2222/tcp"
  end

  test "installs the ServerSudo wrappers for the deploy user (readiness + apply_updates work post-harden)" do
    root = FakeSsh.new
    harden(root: root, deploy: FakeSsh.new(output: "DEPLOY_SUDO_OK"))

    grant = root.commands.find { |c| c.include?("/etc/sudoers.d/conductor") }
    assert grant, "harden must install the scoped ServerSudo grant"
    assert_match(/deploy ALL=\(root\) NOPASSWD:/, grant, "scoped grant must be for the deploy user")
    assert_includes grant, "conductor-check"
  end

  test "SSH hardening runs only AFTER the deploy+sudo verification (no-lockout ordering)" do
    root = FakeSsh.new
    harden(root: root, deploy: FakeSsh.new(output: "DEPLOY_SUDO_OK"))

    provision_i = root.commands.index { |c| c.include?("90-deploy") }
    harden_i    = root.commands.index { |c| c.include?("PermitRootLogin no") }
    assert provision_i && harden_i, "both steps must run"
    assert provision_i < harden_i, "root-disabling SSH hardening must be the last privileged step"
  end

  test "aborts WITHOUT disabling root when deploy+sudo cannot be verified (no lockout)" do
    root = FakeSsh.new
    # deploy connection fails sudo -n → verification fails
    result = harden(root: root, deploy: FakeSsh.new(succeed: false))

    refute result.ok?
    assert_match(/verification failed/i, result.error)
    assert_equal "root", @server.reload.ssh_user, "ssh_user must NOT flip to deploy"
    refute root.commands.any? { |c| c.include?("PermitRootLogin no") }, "root login must never be disabled"
  end

  test "a failing privileged step stops the run and never disables root" do
    root = FakeSsh.new(fail_on: "ufw allow") # firewall step fails — "ufw" alone also matches the wrapper install
    result = harden(root: root, deploy: FakeSsh.new(output: "DEPLOY_SUDO_OK"))

    refute result.ok?
    assert_match(/firewall failed/i, result.error)
    assert_equal "root", @server.reload.ssh_user
    refute root.commands.any? { |c| c.include?("PermitRootLogin no") }
  end

  test "provisioning copies Conductor's key to deploy and grants NOPASSWD sudo" do
    root = FakeSsh.new
    harden(root: root, deploy: FakeSsh.new(output: "DEPLOY_SUDO_OK"))

    provision = root.commands.first
    assert_match %r{/home/deploy/\.ssh/authorized_keys}, provision
    assert_match(/NOPASSWD:ALL/, provision)
  end

  test "whitelists Conductor's connecting IP in fail2ban so it can't self-lock" do
    root = FakeSsh.new
    harden(root: root, deploy: FakeSsh.new(output: "DEPLOY_SUDO_OK"))

    # Matched on the WRITE, not on the filename. The unban wrapper's closing note
    # names this same path when it tells an operator how to persist an ignoreip,
    # so a filename match now finds the sudoers grant first and asserts against
    # the wrong command entirely.
    fw = root.commands.find { |c| c.include?("sudo tee /etc/fail2ban/jail.d/00-conductor-allowlist.local") }
    assert fw, "firewall step must configure a fail2ban allowlist"
    assert_match(/SSH_CLIENT/, fw, "must whitelist the IP Conductor connects from")
    assert_match(/ignoreip = 127\.0\.0\.1/, fw)
    # Under [DEFAULT], so it covers every jail. Under [sshd] it covered one, and
    # the first web or proxy jail added anywhere would have left the management
    # IP bannable by it.
    assert_match(/\[DEFAULT\]\\nignoreip = /, fw,
                 "the allowlist must apply to every jail, not only sshd")
  end

  # The follow-up from the Cloudflare 522 work: `fail2ban-client set ... addignoreip`
  # is RUNTIME only and does not survive a restart. This file is what persists, and
  # it has to accept a CIDR for that to be usable.
  test "the persistent allowlist accepts CIDR ranges, not only bare addresses" do
    ENV["CONDUCTOR_FAIL2BAN_ALLOWLIST"] = "173.245.48.0/20, 2400:cb00::/32"

    assert_equal "173.245.48.0/20 2400:cb00::/32", HardenServer.operator_allowlist
  ensure
    ENV.delete("CONDUCTOR_FAIL2BAN_ALLOWLIST")
  end

  test "includes the operator's configured trusted IPs in the fail2ban allowlist" do
    ENV["CONDUCTOR_FAIL2BAN_ALLOWLIST"] = "59.101.26.90, 203.0.113.7"
    root = FakeSsh.new
    harden(root: root, deploy: FakeSsh.new(output: "DEPLOY_SUDO_OK"))

    fw = root.commands.find { |c| c.include?("ignoreip = ") }
    assert_match(/59\.101\.26\.90/, fw, "operator IP must be whitelisted")
    assert_match(/203\.0\.113\.7/, fw)
  ensure
    ENV.delete("CONDUCTOR_FAIL2BAN_ALLOWLIST")
  end

  test "the operator's own addresses are not written on a customer's server" do
    ENV["CONDUCTOR_FAIL2BAN_ALLOWLIST"] = "203.0.113.7"
    @org.update!(signup_source: "customer")
    script = HardenServer.new(@server.reload).firewall_script
    refute_includes script, "203.0.113.7"
    assert_match(/ignoreip = 127\.0\.0\.1/, script)
  ensure
    ENV.delete("CONDUCTOR_FAIL2BAN_ALLOWLIST")
  end

  # PROVISION with the host's paths in the sandbox.
  def provision(dir)
    stubs = { sudo: 'exec "$@"', id: "exit 0", chown: "exit 0", chmod: "exit 0", visudo: "exit 0", getent: "exit 1",
              install: 'for a; do d=$a; done; mkdir -p "$d"' }
    stubs.each { |name, body| File.write("#{dir}/#{name}", "#!/bin/sh\n#{body}\n"); File.chmod(0o755, "#{dir}/#{name}") }
    FileUtils.mkdir_p("#{dir}/etc/sudoers.d")
    run_shell(HardenServer::PROVISION.gsub(%r{/(home/deploy|root|etc)/}) { "#{dir}/#{$1}/" }, env: { "PATH" => "#{dir}:/usr/bin:/bin" })
  end

  test "root's keys are carried over once and in order, and a root without any is no failure" do
    in_a_sandbox do |dir|
      out, err, status = provision(dir)
      assert_equal 0, status, err
      assert_includes out, "PROVISION_OK"

      FileUtils.mkdir_p("#{dir}/root/.ssh")
      File.write("#{dir}/home/deploy/.ssh/authorized_keys", "restrict ssh-ed25519 AAA mine") # no last newline
      File.write("#{dir}/root/.ssh/authorized_keys", "ssh-ed25519 BBB one\nrestrict ssh-ed25519 AAA mine\n")
      2.times { assert_equal 0, provision(dir).last }
      assert_equal [ "restrict ssh-ed25519 AAA mine", "ssh-ed25519 BBB one" ],
                   File.readlines("#{dir}/home/deploy/.ssh/authorized_keys", chomp: true).reject(&:empty?)

      File.write("#{dir}/grep", "#!/bin/sh\nexit 2\n")
      File.chmod(0o755, "#{dir}/grep")
      refute_equal 0, provision(dir).last, "a real error is one"
    end
  end

  test "operator_allowlist rejects non-IP junk (no shell injection into the script)" do
    ENV["CONDUCTOR_FAIL2BAN_ALLOWLIST"] = "1.2.3.4 ; rm -rf / , 5.6.7.8"
    assert_equal "1.2.3.4 5.6.7.8", HardenServer.operator_allowlist
  ensure
    ENV.delete("CONDUCTOR_FAIL2BAN_ALLOWLIST")
  end

  test "aborts with a legible message when neither root nor deploy+sudo is reachable" do
    unreachable = Class.new do
      def execute(_) = nil
      def success? = false
      def execute_with_status(_) = { success: false, output: "", stderr: "", stdout: "", exit_code: 1 }
    end.new

    SshConnection.stub :new, unreachable do
      result = HardenServer.new(@server).call # no injected seam → resolves via (stubbed) SshConnection
      refute result.ok?
      assert_match(/no privileged access/i, result.error)
      assert_equal "root", @server.reload.ssh_user, "must not flip identity when it couldn't harden"
    end
  end

  test "closes an exposed host Postgres by rebinding off 0.0.0.0" do
    root = FakeSsh.new
    harden(root: root, deploy: FakeSsh.new(output: "DEPLOY_SUDO_OK"))

    close = root.commands.find { |c| c.include?("listen_addresses") }
    assert close, "must run the DB-close step"
    assert_match(/0\\?\.0\\?\.0\\?\.0:5432/, close)
    assert_match(/localhost/, close)
  end
end
