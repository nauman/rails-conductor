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

  def initialize(app, ssh:, edge: nil)
    @app = app
    @ssh = ssh
    @edge = edge || (container_edge? ? Edge.for(app.server, ssh: ssh) : Edge.for(app.server))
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
  def domain = app.domain.downcase

  def publish(upstream)
    unless container_edge?
      others = App.where(server_id: app.server_id).where.not(id: app.id).pluck(:domain).compact_blank.map(&:downcase)
      return edge.move_app(domain: domain, upstream: upstream, window: app.loopback_upstreams, keep: others - [ domain ])
    end

    # Only kamal-proxy checks a target before it uses it.
    edge.publish(domain: domain, upstream: upstream, health_check_path: app.health_check_path) do |route|
      DomainRoute.may_take?(app, route, ssh: @ssh)
    end
    [ domain ]
  end

  # On Caddy the app's own domain speaks for all of them: they are one change.
  def settle(upstream, error)
    there = begin
      edge.domains_on(upstream)
    rescue StandardError => e
      raise Unclear, "#{error.message}, and the edge could not be asked where traffic goes now (#{e.message})"
    end
    raise error unless there.include?(domain)

    container_edge? ? [ domain ] : there
  end
end
