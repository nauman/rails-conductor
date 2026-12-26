# Hatchbox-style one-shot "provision & harden" — you add Conductor's key to the
# box's root, and Conductor takes it the rest of the way ITSELF. Turns an at-risk
# root-login box into a hardened, deploy-user-managed one WITHOUT ever locking
# Conductor out, by ordering the steps so root access is only surrendered after a
# deploy+sudo identity has been provisioned AND verified over a live connection:
#
#   1. provision   — create the `deploy` user + NOPASSWD sudo + Conductor's key
#                    (runs as the current ssh_user, i.e. root)
#   2. verify      — open a SEPARATE connection as `deploy` and confirm `sudo -n`
#                    works. If not, STOP — root stays enabled, no lockout.
#   3. firewall    — ufw (SSH/HTTP/HTTPS + docker subnets so colocated apps keep
#                    reaching host services) + fail2ban
#   4. close_db    — rebind an exposed host Postgres off 0.0.0.0 to loopback + the
#                    docker bridge gateways (colocated containers keep working)
#   5. ssh_harden  — LAST: PermitRootLogin no + PasswordAuthentication no. The
#                    in-flight root connection completes; future ops use deploy.
#   6. flip        — persist server.ssh_user = deploy so Conductor now manages the
#                    box as deploy+sudo. Re-audit and return the grade.
#
# Every step is idempotent, so a re-run on an already-hardened box is a no-op that
# still returns the current audit grade. The SSH seams are injectable for tests.
class HardenServer
  DEPLOY_USER = "deploy".freeze

  Result = Struct.new(:ok, :steps, :audit_status, :error, keyword_init: true) do
    def ok? = ok
  end

  # Idempotent provisioning + hardening scripts. Bash, sudo-guarded, fail-loud.
  PROVISION = <<~BASH.freeze
    set -e
    id #{DEPLOY_USER} >/dev/null 2>&1 || sudo useradd -m -s /bin/bash #{DEPLOY_USER}
    sudo install -d -m 700 -o #{DEPLOY_USER} -g #{DEPLOY_USER} /home/#{DEPLOY_USER}/.ssh
    # MERGE, never overwrite. Carrying root's keys over lets the operator keep their
    # way in, but `cp` also DELETES whatever deploy already authorized — including
    # Conductor's own key, installed by a previous run of this very script. Re-running
    # harden on a hardened box would then remove the credential Conductor manages it
    # with, moments before root is disabled: a lockout built out of two correct-looking
    # steps.
    #
    # This is a MIGRATION step, not an identity step — it makes deploy work the way
    # root did. Conductor's own key is installed separately by ServerIdentity, because
    # "the key that reached root is Conductor's key" is true only on the box you
    # registered from.
    sudo touch /home/#{DEPLOY_USER}/.ssh/authorized_keys
    # APPEND WHAT IS MISSING, PRESERVING ORDER. Two earlier attempts were worse than
    # the `cp` they replaced:
    #
    #   awk "NF && !seen[$0]++"  — Ruby ate the backslash, the inner shell expanded
    #   $0 before awk ran, the dedupe key became constant, and three keys went in
    #   while one came out.
    #
    #   sort -u                  — deduplicates by REORDERING, and sshd uses the
    #   FIRST matching entry. Sorting can move `no-pty KEY` ahead of `restrict KEY`
    #   and thereby GRANT access the operator had restricted.
    #
    # `grep -Fxv -f` emits root's lines that are not already present verbatim, and
    # appending them changes no existing line's position. The leading newline covers
    # a file with no trailing one, which would otherwise splice two keys together.
    sudo sh -c 'echo >> /home/#{DEPLOY_USER}/.ssh/authorized_keys'
    # `|| true` would swallow a real I/O error and let provisioning continue to
    # disabling root having silently copied nothing. grep exits 0 (lines emitted),
    # 1 (none missing — the ordinary idempotent case) and 2 (an actual failure), so
    # only 0 and 1 are success here. No file at all is a root nobody can log in to with
    # a key: there is nothing to carry over.
    sudo sh -c '[ ! -e /root/.ssh/authorized_keys ] || { grep -Fxv -f /home/#{DEPLOY_USER}/.ssh/authorized_keys /root/.ssh/authorized_keys >> /home/#{DEPLOY_USER}/.ssh/authorized_keys; [ $? -le 1 ]; }'
    sudo chown #{DEPLOY_USER}:#{DEPLOY_USER} /home/#{DEPLOY_USER}/.ssh/authorized_keys
    sudo chmod 600 /home/#{DEPLOY_USER}/.ssh/authorized_keys
    echo 'deploy ALL=(ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/90-deploy >/dev/null
    sudo chmod 440 /etc/sudoers.d/90-deploy
    sudo visudo -cf /etc/sudoers.d/90-deploy >/dev/null
    getent group docker >/dev/null 2>&1 && sudo usermod -aG docker #{DEPLOY_USER} || true
    echo PROVISION_OK
  BASH

  VERIFY = "sudo -n true && echo DEPLOY_SUDO_OK".freeze

  # Operator IPs that must never be fail2ban-banned (a laptop/office the operator
  # SSHes in from). Conductor can't auto-detect these — it only knows its own
  # source IP — so they're configured via CONDUCTOR_FAIL2BAN_ALLOWLIST (space- or
  # comma-separated). Conductor's own connecting IP is always added on top.
  IP_TOKEN = %r{\A(?:\d{1,3}(?:\.\d{1,3}){3}|[0-9a-fA-F:]+)(?:/\d{1,3})?\z}

  def self.operator_allowlist
    ENV["CONDUCTOR_FAIL2BAN_ALLOWLIST"].to_s.split(/[\s,]+/).grep(IP_TOKEN).join(" ")
  end

  # The file is on the server, where its owner reads it. The operator's own addresses are
  # no business of a customer.
  def trusted_ips = @server.organization&.untrusted_network_origin? ? "" : self.class.operator_allowlist

  # The packages stay outside the guard, which may end what it wraps at any moment.
  def firewall_script
    <<~BASH + guarded(firewall_rules)
      set -e
      export DEBIAN_FRONTEND=noninteractive
      sudo apt-get install -y -qq ufw fail2ban >/dev/null 2>&1 || true
    BASH
  end

  def firewall_rules
    <<~BASH
      set -e
      # THE PORT THIS SERVER ACTUALLY USES, not just the OpenSSH profile. That
      # profile only covers 22, so enabling UFW on a box that listens on a custom
      # port cuts every subsequent connection — including the identity verification
      # a few steps later, and including root, so leaving root enabled does not
      # rescue it. Both are allowed: the profile for the ordinary case, the explicit
      # port for the rest.
      sudo ufw allow OpenSSH >/dev/null 2>&1 || true
      sudo ufw allow #{@server.ssh_port_or_default}/tcp >/dev/null
      sudo ufw allow 80/tcp >/dev/null
      sudo ufw allow 443/tcp >/dev/null
      # Let containers keep reaching host-bound services (e.g. a colocated Postgres).
      for net in $(docker network ls -q 2>/dev/null | xargs -r docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' 2>/dev/null | tr ' ' '\\n' | grep -E '^(172|10)\\.' | sort -u); do
        sudo ufw allow from "$net" >/dev/null 2>&1 || true
      done
      # CRITICAL: never let fail2ban ban the IP Conductor connects FROM (or the
      # operator on this session), or a burst of legit ops locks management out of
      # a box Conductor owns. $SSH_CLIENT's first field is Conductor's source IP;
      # the operator's trusted IPs come from CONDUCTOR_FAIL2BAN_ALLOWLIST.
      client_ip="${SSH_CLIENT%% *}"
      #
      # [DEFAULT], NOT [sshd]. Today sshd is the only jail this script configures,
      # so the distinction looks academic — but ignoreip under [sshd] protects
      # exactly one jail, and the moment a web or proxy jail is added anywhere the
      # allowlist silently stops covering the management IP it exists to protect.
      # [DEFAULT] applies to every jail, present and future.
      #
      # This file is also the ANSWER to "ignoreip set through fail2ban-client is
      # runtime only". Anything that must survive a restart — including Cloudflare
      # ranges, if an operator decides they want them exempt — belongs in
      # CONDUCTOR_FAIL2BAN_ALLOWLIST, which is written here and persists.
      # CIDRs are accepted, not just bare addresses.
      sudo mkdir -p /etc/fail2ban/jail.d
      printf '[DEFAULT]\\nignoreip = 127.0.0.1/8 ::1 %s #{trusted_ips}\\n\\n[sshd]\\nbantime = 1h\\n' "$client_ip" | sudo tee /etc/fail2ban/jail.d/00-conductor-allowlist.local >/dev/null
      sudo ufw --force enable >/dev/null
      sudo systemctl enable fail2ban >/dev/null 2>&1 || true
      sudo systemctl restart fail2ban >/dev/null 2>&1 || sudo systemctl start fail2ban >/dev/null 2>&1 || true
      echo FIREWALL_OK
    BASH
  end

  CLOSE_DB = <<~BASH.freeze
    set -e
    changed=0
    for conf in /etc/postgresql/*/main/postgresql.conf; do
      [ -f "$conf" ] || continue
      sudo ss -tlnH 2>/dev/null | awk '{print $4}' | grep -q '0\\.0\\.0\\.0:5432' || continue
      gws=$(ip -4 addr show 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | grep -E '^(172|10)\\.' | paste -sd, -)
      addrs="localhost${gws:+,$gws}"
      sudo sed -i "s/^[[:space:]]*#\\?[[:space:]]*listen_addresses[[:space:]]*=.*/listen_addresses = '$addrs'/" "$conf"
      changed=1
    done
    if [ "$changed" = 1 ]; then
      # Reboot-safe ordering: Postgres binds the docker bridge gateways, but those
      # only exist AFTER docker starts. On boot Postgres starts first, silently
      # binds localhost only, and colocated containers crashloop (can't reach the
      # DB). Order Postgres after docker so the gateways exist when it binds.
      sudo mkdir -p /etc/systemd/system/postgresql@.service.d
      printf '[Unit]\\nAfter=docker.service\\nWants=docker.service\\n' | sudo tee /etc/systemd/system/postgresql@.service.d/10-after-docker.conf >/dev/null
      sudo systemctl daemon-reload
      sudo systemctl restart postgresql
      sleep 3
    fi
    echo CLOSE_DB_OK
  BASH

  SSH_HARDEN = <<~BASH.freeze
    set -e
    sudo install -d -m 755 /etc/ssh/sshd_config.d
    printf '%s\\n' 'PermitRootLogin no' 'PasswordAuthentication no' 'KbdInteractiveAuthentication no' 'X11Forwarding no' | sudo tee /etc/ssh/sshd_config.d/10-hardening.conf >/dev/null
    sudo sshd -t
    sudo systemctl reload ssh 2>/dev/null || sudo systemctl reload sshd 2>/dev/null || sudo service ssh reload
    echo SSH_HARDEN_OK
  BASH

  # on_step: called with each step as it finishes, for a caller that shows progress.
  # guard: wraps the shell of the two changes that can shut a login out (SshWayBack).
  # proof: asked after the last change, whether a new login got in. Until it says so nothing
  # is written down, because the server may go back to what it was.
  def initialize(server, root_ssh: nil, deploy_ssh: nil, auditor: nil, on_step: nil, guard: nil, proof: nil)
    @server        = server
    @provided_root = root_ssh                                                # tests inject the privileged seam
    @deploy_ssh    = deploy_ssh || SshConnection.new(server, user: DEPLOY_USER) # freshly-provisioned identity
    @auditor       = auditor
    @on_step       = on_step
    @guard         = guard
    @proof         = proof
    @steps         = []
  end

  def call
    return fail!("SSH not configured") unless @server.ssh_configured?
    return fail!(no_privileged_access) unless privileged_ssh

    run_root("provision", PROVISION) or return failed_result
    return fail!("deploy+sudo verification failed — root left enabled, no lockout") unless deploy_sudo_ok?

    # Install the vetted ScopedSudo wrappers for the deploy user (while root is
    # still reachable) so privileged ops (apply_updates/reboot) AND the "privileged
    # ops readiness" check work via the least-privilege scoped grant — not just the
    # broad grant provisioning laid down for bootstrapping.
    run_root("grant_sudo_wrappers", ServerSudo.grant_command(@server, user: DEPLOY_USER)) or return failed_result

    run_root("firewall", firewall_script) or return failed_result
    run_root("close_db",  CLOSE_DB)  or return failed_result

    # CONDUCTOR'S OWN KEY IS *NOT* INSTALLED HERE, deliberately.
    #
    # It belongs here in principle — registration is the one moment Conductor
    # legitimately holds root — and an earlier version did it, ordered before
    # ssh_harden so a failure would leave root enabled. That gate is real but it is
    # not sufficient, and an audit walked out why:
    #
    #   * hardening is a SEQUENCE OF NON-TRANSACTIONAL MUTATIONS. Verifying access
    #     before the last one does not prove access survives it. SSH_HARDEN can
    #     disable an authentication method the verified connection was relying on,
    #     and nothing re-verifies after the reload.
    #   * UFW is enabled BEFORE that verification, and an existing deny rule for the
    #     SSH port still wins over the allow added after it.
    #   * an interruption between the reload and `ssh_user` being persisted leaves
    #     Conductor configured for a user it can no longer use.
    #
    # Adding a new failure mode into that sequence makes those paths more reachable,
    # not less. So the install is an explicit operator action instead —
    # `conductor_server action: repair_identity` — run on a box that is still
    # reachable and can be recovered if it goes wrong.
    #
    # Doing it here needs post-hardening verification with automatic rollback, which
    # is a design change rather than a step. See the session log.
    run_root("ssh_harden", guarded(SSH_HARDEN)) or return failed_result

    if @proof && (doubt = @proof.call)
      return fail!(doubt)
    end

    @server.update!(ssh_user: DEPLOY_USER)

    audit = (@auditor || ServerAudit.new(@server)).audit
    @server.record_audit!(audit.status, findings: audit.checks) if audit.ok?

    Result.new(ok: true, steps: @steps, audit_status: (audit.ok? ? audit.status : nil), error: nil)
  end

  # Said only after both identities were tried (see #privileged_ssh).
  def no_privileged_access
    "no privileged access to #{@server.name}: add Conductor's key to root@#{@server.ip_address} " \
      "(the Hatchbox model provisions via root), or ensure the deploy user has passwordless sudo"
  end

  # The connection used for privileged steps. The server's ssh_user is the
  # app-ops identity (often a deploy user WITHOUT passwordless sudo), which can't
  # bootstrap hardening — so resolve a connection that actually holds privilege:
  #   1. root — the Hatchbox model puts Conductor's key on root; an un-hardened
  #      box still permits root login, so this is the normal path.
  #   2. the deploy user IF it already has passwordless sudo — the case when
  #      re-running harden on an already-hardened box (root is off by then).
  # nil when neither works, so call() aborts with a legible message instead of
  # failing every step with an opaque sudo-password error.
  def privileged_ssh
    return @provided_root if @provided_root
    return @privileged if defined?(@privileged)

    @privileged =
      begin
        root = SshConnection.new(@server, user: "root")
        root.execute("echo ok")
        if root.success?
          root
        else
          du = SshConnection.new(@server, user: DEPLOY_USER)
          du.execute_with_status("sudo -n true")[:success] ? du : nil
        end
      end
  end

  private

  def guarded(script) = @guard ? @guard.call(script) : script

  def run_root(name, script)
    res = privileged_ssh.execute_with_status(script)
    record(step: name, ok: res[:success])
    return true if res[:success]

    @error = "#{name} failed: #{(res[:stderr].presence || res[:output]).to_s.strip[0, 300]}"
    false
  end

  # Verify the freshly-created deploy identity can log in AND sudo, over a live
  # connection — the gate that guarantees disabling root can't lock Conductor out.
  def deploy_sudo_ok?
    res = @deploy_ssh.execute_with_status(VERIFY)
    ok = res[:success] && res[:output].to_s.include?("DEPLOY_SUDO_OK")
    record(step: "verify_deploy_sudo", ok: ok)
    ok
  end

  def record(step)
    @steps << step
    @on_step&.call(step)
  end

  def failed_result
    Result.new(ok: false, steps: @steps, audit_status: nil, error: @error)
  end

  def fail!(message)
    @error = message
    failed_result
  end
end
