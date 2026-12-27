require "shellwords"

# Moves every hostname of an app to a new upstream, together or not at all.
#
# On Caddy an app can have more hostnames than the one in its record: a www alias, a
# wildcard. They used to be moved one by one, so a failure on the second left the first
# on a container that the undo then removed. And they were looked for on the app's fixed
# port only, while an app that has been deployed without downtime serves from a port in
# its candidate window: the second such deploy found no alias and drained the container
# they all still pointed at.
#
# An error does not say whether the change was made: the answer can be lost after the
# edge acted on it. So the edge is asked, and the caller hears one of three things:
# it returns (traffic is on the new upstream), it raises the error (traffic is where it
# was), or it raises Unclear (neither container may be removed).
class EdgeMove
  class Unclear < StandardError; end

  # allowed: on kamal-proxy, the route that the caller asked about before it removed the
  # container behind it. It is the app's still: with that container gone it is nobody's.
  def initialize(app, ssh:, edge: nil, allowed: nil)
    @app = app
    @ssh = ssh
    @allowed = allowed
    @edge = edge || (container_edge? ? Edge.for(app.server, ssh: ssh) : Edge.for(app.server))
  end

  # Where the app serves from now, for a caller that removes its container before it moves
  # the hostnames. #to does this by itself.
  def look
    own_addresses unless container_edge?
    self
  end

  # The hostnames that were moved.
  def to(upstream)
    publish(upstream)
  rescue StandardError => e
    settle(upstream, e)
  end

  private

  attr_reader :app, :edge

  def container_edge? = app.server&.edge_type == "kamal_proxy"
  def domain = app.domain&.downcase

  def publish(upstream)
    return edge.move_app(**on_caddy(upstream)) unless container_edge?

    # Only kamal-proxy checks a target before it uses it.
    edge.publish(domain: domain, upstream: upstream, health_check_path: app.health_check_path) do |route|
      route == @allowed || DomainRoute.may_take?(app, route, ssh: @ssh)
    end
    [ domain ]
  end

  def on_caddy(upstream)
    others = App.where(server_id: app.server_id).where.not(id: app.id).pluck(:domain).compact_blank.map(&:downcase)
    { domain: domain, upstream: upstream, window: app.loopback_upstreams, own: own_addresses, keep: others - [ domain ] }
  end

  # The fixed port, and what the app's own containers publish: Docker knows whose a port in
  # the candidate window is, and the look of a route does not say.
  def own_addresses
    @own_addresses ||= begin
      res = @ssh.execute_with_status("docker ps --filter #{Shellwords.escape("label=service=#{app.resource_key}")} " \
                                     "--filter label=conductor.infra_revision --format '{{.Ports}}'")
      raise CaddyClient::Error, "could not list the app's containers" unless res[:success]

      [ app.home_upstream, *res[:output].to_s.scan(/:(\d+)->/).flatten.uniq.map { |port| "127.0.0.1:#{port}" } ].compact
    end
  end

  # They are one change, but some can have been on the new address before it.
  def settle(upstream, error)
    here, elsewhere = begin
      where_now(upstream)
    rescue StandardError => e
      raise Unclear, "#{error.message}, and the edge could not be asked where traffic goes now (#{e.message})"
    end
    raise error if here.empty?
    return here if elsewhere.empty?

    raise Unclear, "#{error.message}, and #{here.join(', ')} is on the new address while #{elsewhere.join(', ')} is not"
  end

  def where_now(upstream)
    return edge.app_now(**on_caddy(upstream)).values_at(:here, :elsewhere) unless container_edge?

    [ edge.domains_on(upstream) & [ domain ], [] ]
  end
end
