require "shellwords"
require "fileutils"
require "tmpdir"

# Kamal as the OPS harness, not just a deploy driver (ADR 0003/0004).
#
# The edge is an independent axis: a host-Caddy app publishes a fixed port and
# never boots kamal-proxy, and that must NOT disable `kamal app logs / exec /
# details`. Those verbs know the app's roles, its destination overlay and which
# release is current — reaching for raw `docker logs` throws all of that away and
# leaves Conductor guessing at container names, which is how an ops read ends up
# tailing a `_replaced_` leftover instead of the live release.
#
# So: whenever the app carries a real kamal config, ops go through kamal. Callers
# ask #available? and fall back only when it says no — and report which path they
# used, because "these are the logs" means something different in each case.
#
# The live-app harness. Its app commands never deploy, boot, start, stop, or
# create a container; commands inside the live app always use `app exec --reuse`.
# Edge mutations are exposed only to EdgeOperations, and deploy/rollback belong
# to KamalDeployer's explicit transaction boundary.
class KamalOps
  include RepoCheckout
  Result = Struct.new(:ok, :output, :via, :error, :timed_out, keyword_init: true) do
    def timed_out? = !!timed_out
    def ok? = ok
  end

  DEFAULT_TAIL = 200
  MAX_TAIL = 2000

  def initialize(app, shell: nil, target_server: nil)
    @app = app
    @shell = shell || LocalShell.new
    @target_server = target_server
  end

  # "Can kamal actually answer right now?" — not merely "does a file exist". The
  # edge type is deliberately NOT consulted: a disabled proxy is still a kamal app.
  #
  # This distinction is the whole point. An externally-driven app's config
  # deliberately points
  # its hosts at `<app>-does-not-deploy-via-kamal.invalid` (RFC 2606, can never
  # resolve) so `kamal deploy` is impossible. But nuking the HOSTS breaks every
  # kamal verb, not just deploy — so an agent that ran `kamal app logs`, watched it
  # die at DNS, and concluded "kamal cannot be used for this app" was misled by our
  # own configuration rather than by kamal. Answer honestly, and say why.
  def available? = unavailable_reason.nil?

  # nil when kamal can answer; otherwise a sentence a reader can act on.
  def unavailable_reason
    # ASK THE DRIVER QUESTION, NOT THE ARTIFACT ONE.
    #
    # `app.kamal?` reads deploy_method, which is the ARTIFACT contract — how the
    # image is built and addressed. Whether kamal can operate this app is the
    # DRIVER axis, and FleetCanon already splits the two precisely because
    # deploy_method conflates them.
    #
    # An externally-driven app legitimately keeps deploy_method "kamal": it really
    # is a kamal-built image, and something else performs the roll. Its repo config
    # can therefore point deliberately nowhere. Trusting the artifact answer here
    # meant attempting kamal anyway, waiting out a DNS failure against a host that
    # was never meant to resolve, and reporting THAT — while the operator's actual
    # question, "then what does deploy it", went unanswered.
    # Every kamal verb parses the repo's deploy.yml (ERB) on this host.
    refusal = @app.current_control_plane_refusal
    return refusal if refusal

    if FleetCanon.shape_for(@app)[:driver] == "external"
      return "#{@app.name} does not deploy via kamal — Conductor is not its driver. " \
             "Its recorded path: #{@app.deploy_hold_reason.to_s.strip.presence || 'see the app notes'}"
    end

    return "#{@app.name} does not deploy via kamal (deploy_method: #{@app.deploy_method})" unless @app.kamal?

    # Checked BEFORE materialize: an app_root that does not resolve inside the
    # checkout must never reach a path that writes files.
    if @app.app_root.present? && app_dir.nil?
      return "#{@app.name} app_root '#{@app.app_root}' does not resolve to a directory inside its " \
             "checkout at #{checkout_dir} — refusing to operate outside the repository"
    end

    if @app.self_describing? && !File.exist?(deploy_config_path)
      materialize_ops_config
      return "#{@app.name} Kamal config could not be materialized: #{@materialize_error}" if @materialize_error
    end
    return "#{@app.name} has no kamal config checked out at #{deploy_config_path}" unless File.exist?(deploy_config_path)

    nil
  end

  def logs(tail: DEFAULT_TAIL, role: nil)
    run(gateway.logs(lines: bounded(tail), role: role))
  end

  # A command in the live release, through kamal rather than a hand-built
  # `docker exec` against a container name we guessed.
  def exec(command, timeout: nil)
    run(gateway.exec_live(command), timeout:)
  end

  # The interactive form is exposed for callers that can attach a TTY. Keeping
  # it here ensures Rails console uses the same destination, secrets, and live
  # release selection as logs and exec.
  def console
    run(gateway.exec_live("bin/rails console", interactive: true))
  end

  def details
    run(gateway.details)
  end

  private

  def run(verb, timeout: nil)
    return unavailable unless available?

    ssh_home, key_file = prepare_ssh_home
    write_secrets_file
    shell_opts = { chdir: app_dir, env: ops_env(key_file, ssh_home) }
    shell_opts[:timeout] = timeout if timeout
    result = @shell.run("bash", "-lc", "#{kamal_bin} #{verb}", **shell_opts)
    timed_out = result.timed_out?

    Result.new(ok: result.success?, output: result.output.to_s, via: "kamal", timed_out: timed_out,
               error: if timed_out then "kamal #{verb} timed out after #{timeout}s"
                      elsif !result.success? then "kamal #{verb} failed (exit #{result.exit_code})"
                      end)
  ensure
    # Never leave a private key or SSH config on disk after an ops read.
    FileUtils.remove_entry(ssh_home) if ssh_home && Dir.exist?(ssh_home)
  end

  def unavailable
    Result.new(ok: false, output: "", via: nil, error: unavailable_reason)
  end

  def ops_env(key_file, ssh_home)
    env = @app.env_variables.each_with_object({}) { |v, h| h[v.key] = v.value }
    # Same as a deploy: Kamal evaluates the repo's deploy.yml first, and it may
    # ENV.fetch the registry login the organization now supplies.
    env.merge!(@app.inherited_registry_pairs.to_h)
    # And as in a deploy, the pointers in the generated secrets file resolve from here:
    # `app boot` would otherwise restart the app with an empty DATABASE_URL.
    env.merge!(@app.derived_database_urls(server: server))
    env["DEPLOY_SERVER_IP"] ||= server&.ip_address
    env["DEPLOY_SSH_USER"]  ||= server&.ssh_user_or_default
    env["APP_HOST"]         ||= @app.domain if @app.domain.present?
    env["SSH_KEYS"] = key_file if key_file # consumed by deploy.yml ssh.keys
    env["HOME"] = ssh_home if ssh_home # Net::SSH reads the target IdentityFile from here
    env["VERSION"] ||= live_version
    env.compact
  end

  def prepare_ssh_home
    key = server&.ssh_key&.private_key
    return [ nil, nil ] if key.blank?

    FileUtils.mkdir_p(workspace)
    home = Dir.mktmpdir("kamal-ops-#{@app.slug}-", workspace)
    ssh_dir = File.join(home, ".ssh")
    FileUtils.mkdir_p(ssh_dir)
    File.chmod(0o700, ssh_dir)

    identity = File.join(ssh_dir, "identity")
    File.write(identity, key.end_with?("\n") ? key : "#{key}\n")
    File.chmod(0o600, identity)

    known_hosts = File.join(ssh_dir, "known_hosts")
    File.write(known_hosts, "")
    File.chmod(0o600, known_hosts)

    config = <<~CFG
      Host #{server.ip_address}
        User #{server.ssh_user_or_default}
        IdentityFile #{identity}
        IdentitiesOnly yes
        StrictHostKeyChecking accept-new
        UserKnownHostsFile #{known_hosts}
    CFG
    config_path = File.join(ssh_dir, "config")
    File.write(config_path, config)
    File.chmod(0o600, config_path)

    [ home, identity ]
  end

  # Kamal resolves secret references from the checkout, so an ops verb needs the
  # same file a deploy writes — otherwise `app exec` dies resolving a secret.
  def write_secrets_file
    dir = ensure_app_dir
    return unless dir

    path = File.join(dir, ".kamal", "secrets")
    content = KamalEnvWriter.secrets_content(@app, server: server)
    return if content.to_s.strip.empty?

    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  # The deploy workspace lives inside Conductor's replaceable container. A
  # control-plane redeploy therefore removes app checkouts, but self-describing
  # apps already carry every coordinate Conductor needs to reconstruct the Kamal
  # ops harness. Materialize a minimal destination-required base plus the same
  # generated overlay/secrets used by deploy; no source clone or new app
  # container is needed for logs/details/exec --reuse.
  def materialize_ops_config
    dir = ensure_app_dir
    unless dir
      @materialize_error = "app_root '#{@app.app_root}' does not resolve to a directory inside the checkout"
      return
    end

    config_path = File.join(dir, "config", "deploy.yml")
    FileUtils.mkdir_p(File.dirname(config_path))
    unless File.exist?(config_path)
      File.write(config_path, <<~YAML)
        require_destination: true
        builder:
          arch: amd64
      YAML
    end
    KamalConfig.new(@app, target_server: @target_server).files.each do |relative_path, content|
      path = File.join(dir, relative_path)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
    end
    @materialize_error = nil
  rescue StandardError => e
    @materialize_error = e.message
  end

  def server = @target_server || @app.server
  def live_version = @app.deployments.successful.recent.first&.target_version
  def deploy_config_path = app_dir ? File.join(app_dir, "config", "deploy.yml") : nil

  # Ops mirrors the deploy's split: git owns checkout_dir, Kamal owns the app
  # inside it. `composed_app_dir` is where the app SHOULD be (usable before the
  # directory exists, so materialize can create it); `app_dir` is where it
  # actually resolves, refusing a link that leaves the checkout. Falling back to
  # checkout_dir on an escape would silently operate the wrong tree, so an
  # unresolvable app_root yields the composed path and the existing
  # "no kamal config checked out" guard then reports it.
  def composed_app_dir
    root = @app.app_root.presence
    root ? File.join(checkout_dir, root) : checkout_dir
  end

  # Deliberately NO fallback to composed_app_dir. An earlier version fell back on
  # the composed path "because the missing-config guard would report it" — which was
  # wrong in the one direction that mattered: materialize_ops_config CREATES that
  # config, so the guard then passed and Kamal ran with chdir outside the checkout,
  # after writing files through the escaping link. nil means unavailable, full stop.
  def app_dir = contained_app_dir(checkout_dir, @app.app_root)

  # Create the app directory before resolving it, so a first materialize on a
  # fresh checkout works; returns nil when it still cannot be contained.
  def ensure_app_dir
    FileUtils.mkdir_p(composed_app_dir)
    contained_app_dir(checkout_dir, @app.app_root)
  rescue StandardError
    nil
  end

  def checkout_dir = File.join(workspace, @app.slug)
  def workspace = ENV.fetch("KAMAL_WORKSPACE", Rails.root.join("tmp", "kamal").to_s)
  def kamal_bin = KamalCommand.executable
  def bounded(tail) = [ [ tail.to_i, 1 ].max, MAX_TAIL ].min
  def gateway = @gateway ||= KamalGateway.new(destination: destination_name)
  def destination_name = @app.self_describing? ? KamalConfig::DESTINATION : nil
end
