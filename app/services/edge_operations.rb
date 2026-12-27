require "shellwords"


# The command boundary for operations that are commonly mistaken for raw Kamal
# commands. Kamal-proxy and Caddy have different control planes; dispatch here
# so Caddy never accidentally starts, stops, or reconfigures kamal-proxy.
class EdgeOperations
  class UnsupportedOperation < StandardError; end

  # Somebody is waiting for the page.
  EDGE_WAIT = 10

  def initialize(app, caddy_client: nil, kamal_edge: nil, health_check: nil, user: nil, force: false, ssh: nil)
    @app = app
    @caddy = caddy_client
    @kamal = kamal_edge
    @health_check = health_check
    @user = user
    @force = force
    @ssh = ssh
  end

  def proxy(action)
    case edge
    when "caddy"
      return caddy.fetch_managed_routes if action.to_sym == :inspect
      return live! if action.to_sym == :reconcile

      raise UnsupportedOperation, "Caddy edge owns proxy operations; use route inspection/reconciliation, not kamal proxy #{action}"
    when "kamal_proxy"
      require_kamal.proxy(action)
    else
      raise UnsupportedOperation, "cannot operate an undetected edge: #{edge.inspect}"
    end
  end

  # Stable Conductor operation vocabulary for UI/MCP callers. The callers do
  # not need to know whether the app is fronted by Caddy or kamal-proxy.
  def call(operation, message: nil)
    case operation.to_s
    when "inspect"
      proxy(:inspect)
    when "reconcile"
      proxy(:reconcile)
    when "redeploy"
      redeploy!
    when "maintenance"
      maintenance!(message: message.presence || "This application is temporarily unavailable for maintenance.")
    when "live"
      live!
    else
      raise UnsupportedOperation, "unknown edge operation #{operation.inspect}"
    end
  end

  def redeploy!
    deployment, status, = @app.start_deployment!(user: @user, force: @force)
    return status if status == :started || status == :already_running

    raise UnsupportedOperation, "redeploy blocked for #{@app.name} (deployment #{deployment&.id})"
  end

  def maintenance!(message: "This application is temporarily unavailable for maintenance.")
    ensure_domain!
    if edge == "caddy"
      result = caddy.maintenance(domain: @app.domain, message: message)
    else
      result = require_kamal.maintenance(message: message)
    end

    @app.update!(maintenance_mode: true, maintenance_message: message)
    result
  end

  def live!
    ensure_domain!
    if edge == "caddy"
      # The port is looked up with the lock held: a deploy could move the app in between,
      # and this would send the domain back to the container it removed.
      result = EdgeLock.hold(@app, wait: EDGE_WAIT) do
        @app.reload
        raise UnsupportedOperation, "refusing to restore #{@app.name}: app health is not current" unless healthy_for_edge?

        caddy.live(domain: @app.domain, upstream: caddy_upstream)
      end
    else
      result = require_kamal.live
    end

    @app.update!(maintenance_mode: false, maintenance_message: nil)
    result
  rescue EdgeLock::Busy => e
    raise UnsupportedOperation, "#{e.message}; try again in a minute"
  end

  private

  def edge = @app.server&.edge_type

  def caddy
    @caddy ||= CaddyClient.new(@app.server)
  end

  def require_kamal
    @kamal || raise(UnsupportedOperation, "Kamal edge adapter is required for kamal-proxy operations")
  end

  def ensure_domain!
    raise UnsupportedOperation, "#{@app.name} has no domain to put into maintenance/live mode" if @app.domain.blank?
  end

  def caddy_upstream
    port = @app.published_port
    raise UnsupportedOperation, "#{@app.name} host-published port is not recorded" if port.blank?

    "127.0.0.1:#{(serving_port if @app.docker?) || port}"
  end

  # A Docker app that was deployed without downtime serves from a port in its candidate
  # window, not from its fixed one.
  def serving_port
    return if @app.container_id.blank?

    ssh = @ssh || SshConnection.new(@app.server)
    res = ssh.execute_with_status("docker port #{Shellwords.escape(@app.container_id)} #{@app.runtime_port.to_i}/tcp")
    # Bound to loopback by a deploy without downtime, to every address by a rollback.
    port = res[:output].to_s[/^(?:127\.0\.0\.1|0\.0\.0\.0|\[::\]|::):(\d+)\s*$/, 1]
    return port if res[:success] && port

    raise UnsupportedOperation, "could not see which port #{@app.name}'s container serves on, so its route was left as it is"
  end

  def healthy_for_edge?
    return @health_check.call if @health_check

    @app.container_status == "running" && @app.status == "running" && @app.status_fresh?
  end
end
