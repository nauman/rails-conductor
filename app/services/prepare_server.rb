# "Prepare this server": takes a bare box Conductor can reach as root to one an app
# can be deployed to, with nobody logging in to it.
#
#   check     — an apt system, with nothing else on ports 80 and 443. Changes nothing.
#   packages  — sudo, ufw, fail2ban, curl; waits out a new box's first-boot updates.
#   docker    — installed if absent, started, and with its group.
#   guard     — the server's own way back, should the next step shut everyone out.
#   harden    — HardenServer, unchanged: the deploy user (which joins the docker
#               group made above), firewall, SSH. It alone decides when root goes.
#   reached   — a new login as deploy, which calls the guard off.
#   proxy     — as deploy: the `kamal` network and kamal-proxy on 80 and 443.
#
# Docker comes before hardening so the group exists when deploy is created, and so
# an install that fails leaves the way in exactly as it was. The proxy comes after,
# as deploy, which is also the proof that deploy can use Docker.
#
# Every step can be repeated, so a run that stopped is simply run again. One that stopped
# after `guard` first has to be undone by the server, which refuses a new one until then.
class PrepareServer
  # The run Kamal 2 does itself, so `kamal proxy` commands find what they expect.
  PROXY_VERSION = "v0.10.5".freeze
  NETWORK = "kamal".freeze

  # What the person agrees to: this is the part that can shut THEM out.
  ACKNOWLEDGEMENT = "Password logins and root logins will be turned off. Every SSH key root accepts " \
                    "today will work for the new deploy user instead. If you log in with a password, " \
                    "add your own SSH key to the server first.".freeze

  BEHIND_CADDY = "Or keep Caddy: Conductor can deploy apps behind it without preparing the server, " \
                 "once the deploy user can use Docker.".freeze

  Result = Struct.new(:ok, :steps, :audit_status, :error, keyword_init: true) do
    def ok? = ok
  end

  AUTH_LOG = "/var/log/auth.log".freeze
  FAIL2BAN_JAILS = "/etc/fail2ban/jail.d".freeze

  AS_ROOT = <<~'SH'.freeze
    as_root=""
    [ "$(id -u)" = 0 ] || as_root="sudo -n"
  SH

  # The ports are read from /proc, which every server has; `ss` only adds a name.
  CHECK = <<~SH.freeze
    #{AS_ROOT}
    command -v apt-get >/dev/null 2>&1 || {
      echo "Conductor can prepare Ubuntu or Debian servers; this one has no apt-get." >&2; exit 3; }
    blind() {
      echo "Conductor could not see which ports are in use on this server. Nothing was changed." >&2; exit 3; }
    table=$(cat /proc/net/tcp) && [ -n "$table" ] || blind
    [ ! -e /proc/net/tcp6 ] || table6=$(cat /proc/net/tcp6) || blind
    # Prints used or free. Anything else means that it could not tell.
    port_is() {
      printf '%s\\n' "$table" "$table6" |
        awk -v want="$1\$" '$4 == "0A" && $2 ~ want { found = 1 } END { print (found ? "used" : "free") }'
    }
    running=no
    if command -v docker >/dev/null 2>&1; then
      running=$($as_root docker container inspect -f '{{.State.Running}}' kamal-proxy 2>/dev/null) || running=no
    fi
    if [ "$running" = true ]; then
      { $as_root docker port kamal-proxy 80/tcp | grep -q '^0\\.0\\.0\\.0:80$' &&
        $as_root docker port kamal-proxy 443/tcp | grep -q '^0\\.0\\.0\\.0:443$'; } 2>/dev/null || {
        echo "A kamal-proxy is running on this server but does not publish ports 80 and 443. Nothing was changed." >&2; exit 3; }
    else
      for port in 80:0050 443:01BB; do
        case "$(port_is ":${port#*:}")" in free) continue ;; used) ;; *) blind ;; esac
        holder=$($as_root ss -tlnpH "sport = :${port%:*}" 2>/dev/null | sed -n 's/.*users:(("\\([^"]*\\)".*/\\1/p' | head -n 1)
        echo "port ${port%:*} is already used by ${holder:-another program}. Conductor's proxy needs ports 80 and 443: stop or remove it, then prepare the server again. Nothing was changed." >&2
        exit 3
      done
    fi
    for conf in /etc/postgresql/*/main/postgresql.conf; do
      [ -f "$conf" ] || continue
      case "$(port_is '^00000000:1538')" in free) continue ;; used) ;; *) blind ;; esac
      echo "Postgres on this server accepts connections from outside. Preparing would close that and restart it, so Conductor left everything as it is: this is for new servers." >&2
      exit 3
    done
    echo CHECK_OK
  SH

  # A new VPS is often still running its first-boot updates, which hold apt's lock.
  PACKAGES = <<~SH.freeze
    #{AS_ROOT}
    if command -v cloud-init >/dev/null 2>&1; then
      timeout 300 cloud-init status --wait >/dev/null 2>&1 || true
    fi
    try=1
    until $as_root apt-get -o DPkg::Lock::Timeout=120 update -qq >/dev/null &&
          $as_root env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y -qq \\
            sudo curl ca-certificates iproute2 ufw fail2ban python3-systemd >/dev/null; do
      [ "$try" -lt 6 ] || { echo "apt could not install the packages after $try tries" >&2; exit 4; }
      try=$(( try + 1 ))
      sleep 20
    done
    # Debian 12 keeps the SSH log only in the journal; fail2ban's default looks for a
    # file and stops when there is none. HardenServer restarts it after this.
    if [ ! -e #{AUTH_LOG} ]; then
      printf '[sshd]\\nbackend = systemd\\n' | $as_root tee #{FAIL2BAN_JAILS}/00-conductor-sshd-backend.local >/dev/null || exit 4
    fi
    echo PACKAGES_OK
  SH

  DOCKER = <<~SH.freeze
    #{AS_ROOT}
    # The client alone is what an interrupted install leaves, so it proves nothing.
    installed() {
      $as_root docker info >/dev/null 2>&1 || { command -v docker && command -v dockerd; } >/dev/null 2>&1
    }
    try=1
    while ! installed; do
      script=$(mktemp) || exit 4
      # To a file, not into a pipe: a pipe reports the shell's status, so a failed
      # download would look like an install that worked.
      if curl -fsSL https://get.docker.com -o "$script" && $as_root sh "$script" >/dev/null; then
        rm -f "$script"
        installed && break
      fi
      rm -f "$script"
      [ "$try" -lt 3 ] || { echo "Docker could not be installed after $try tries" >&2; exit 4; }
      try=$(( try + 1 ))
      sleep 20
    done
    getent group docker >/dev/null 2>&1 || $as_root groupadd docker || exit 4
    $as_root systemctl enable --now docker >/dev/null 2>&1 || $as_root service docker start >/dev/null 2>&1 || true
    try=1
    until $as_root docker info >/dev/null 2>&1; do
      [ "$try" -lt 30 ] || { echo "Docker is installed but its service did not start" >&2; exit 4; }
      try=$(( try + 1 ))
      sleep 2
    done
    echo DOCKER_OK
  SH

  PROXY = <<~SH.freeze
    docker info >/dev/null 2>&1 || {
      echo "$(id -un 2>/dev/null) cannot use Docker on this server" >&2; exit 4; }
    docker network inspect #{NETWORK} >/dev/null 2>&1 || docker network create #{NETWORK} >/dev/null || exit 4
    running=$(docker container inspect -f '{{.State.Running}}' kamal-proxy 2>/dev/null) || running=absent
    case "$running" in
      true) ;;
      false) docker start kamal-proxy >/dev/null || exit 4 ;;
      *)
        mkdir -p "$HOME/.kamal/proxy/apps-config" || exit 4
        # Without this file a later `kamal proxy reboot` goes back to its own minimum.
        [ -s "$HOME/.kamal/proxy/image_version" ] || echo #{PROXY_VERSION} > "$HOME/.kamal/proxy/image_version"
        # Made, then started: only a container this run made is ever removed.
        made=$(docker create --name kamal-proxy --network #{NETWORK} --restart unless-stopped \\
          --volume kamal-proxy-config:/home/kamal-proxy/.config/kamal-proxy \\
          --volume "$HOME/.kamal/proxy/apps-config:/home/kamal-proxy/.apps-config" \\
          --publish 80:80 --publish 443:443 --log-opt max-size=10m \\
          basecamp/kamal-proxy:#{PROXY_VERSION}) || { echo "the proxy could not be created" >&2; exit 4; }
        docker start "$made" >/dev/null || {
          docker rm "$made" >/dev/null 2>&1
          echo "the proxy could not be started" >&2; exit 4; }
        ;;
    esac
    for port in 80 443; do
      docker port kamal-proxy "$port/tcp" 2>/dev/null | grep -q "^0\\.0\\.0\\.0:$port\$" || {
        echo "the proxy on this server does not have port $port, so it cannot serve HTTPS" >&2; exit 4; }
    done
    docker container inspect -f '{{json .NetworkSettings.Networks}}' kamal-proxy | grep -q '"#{NETWORK}"' ||
      docker network connect #{NETWORK} kamal-proxy || exit 4
    # Any answer will do: with no app yet, it is a 404.
    try=1
    until curl -s -o /dev/null --max-time 5 http://127.0.0.1:80/; do
      [ "$try" -lt 15 ] || { echo "the proxy started but did not answer on port 80" >&2; exit 4; }
      try=$(( try + 1 ))
      sleep 2
    done
    echo PROXY_OK
  SH

  # progress: called with the steps so far, after each one.
  def initialize(server, root_ssh: nil, deploy_ssh: nil, auditor: nil, progress: nil, after: nil)
    @server = server
    @way_back = SshWayBack.new
    @harden = HardenServer.new(server, root_ssh: root_ssh, deploy_ssh: deploy_ssh, auditor: auditor,
                               on_step: ->(step) { record(step) }, guard: @way_back.method(:guard),
                               proof: -> { login_doubt })
    @deploy_ssh = deploy_ssh
    @progress = progress
    @after = after || -> { refresh_what_conductor_knows }
    @steps = []
  end

  def call
    return failed("SSH not configured") unless @server.ssh_configured?

    @privileged = @harden.privileged_ssh or return failed(@harden.no_privileged_access)

    run("check", CHECK, @privileged) or return failed(with_the_web_server_named(@error))
    run("packages", PACKAGES, @privileged) or return failed
    run("docker", DOCKER, @privileged) or return failed

    run("guard", @way_back.arm, @privileged) or return failed

    hardened = @harden.call
    return failed("#{hardened.error.to_s.strip.delete_suffix(":")}. #{SshWayBack::PROMISE}") unless hardened.ok?

    run("proxy", PROXY, new_login) or return failed

    @after.call
    Result.new(ok: true, steps: @steps, audit_status: hardened.audit_status)
  end

  private

  # A new connection: that is what proves the way in, and group membership is decided when
  # a session starts.
  def new_login = @deploy_ssh || SshConnection.new(@server, user: HardenServer::DEPLOY_USER)

  # Why it is not sure that the way in survived, or nil. Asked at once, before anything
  # slow: the server's clock is running.
  def login_doubt
    return if run("reached", @way_back.reached, new_login)

    "Conductor could not confirm its login after changing the firewall and SSH (#{@error})"
  end

  def run(name, script, ssh)
    res = ssh.execute_with_status(script)
    ok = res[:success] && res[:stdout].to_s.include?("#{name.upcase}_OK")
    @error = reason(res) unless ok
    record(step: name, ok: ok)
    ok
  end

  # What the step said last, without the locale warning a bare box adds to everything.
  def reason(res)
    said = (res[:stderr].presence || res[:output]).to_s.lines.reject { |l| l.include?("setlocale") }.join.strip
    said.last(500).presence || "The step stopped without saying why (exit #{res[:exit_code]})."
  end

  def record(step)
    @steps << step
    @progress&.call(@steps)
  end

  def failed(message = @error) = Result.new(ok: false, steps: @steps, error: message)

  # A refusal is often the first look at what runs there, so it is kept: an app can be
  # deployed behind Caddy, and only the record says that it has to be.
  def with_the_web_server_named(error)
    return error unless error.include?("is already used by caddy")

    EdgeDetector.new(@server, ssh: @privileged).fill_in!
    return error unless @server.edge_type == "caddy"

    "#{error} #{BEHIND_CADDY}"
  end

  # So the pages and the deploy preflight see the server as it is now.
  def refresh_what_conductor_knows
    EdgeDetector.new(@server).detect_and_update!
    ServerMetrics.new(@server).fetch_and_update!
  end
end
