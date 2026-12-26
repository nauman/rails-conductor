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
    @edge = edge || (container_edge? ? Edge.for(app.server, ssh: ssh) : Edge.for(app.server))
  end

  # The hostnames that were moved.
  def to(upstream)
    hosts = domains
    begin
      publish(hosts, upstream)
    rescue StandardError => e
      settle(hosts, upstream, e)
    end
    hosts
  end

  private

  attr_reader :app, :edge

  def container_edge? = app.server&.edge_type == "kamal_proxy"

  def domains
    own = app.domain.downcase
    return [ own ] if container_edge?

    # A window is shared by ids 4,000 apart, and a fixed port by whoever took it last.
    others = App.where(server_id: app.server_id).where.not(id: app.id).pluck(:domain).compact_blank.map(&:downcase)
    ([ own ] + (edge.managed_domains_for_upstream(app.loopback_upstreams) - others)).uniq
  end

  def publish(hosts, upstream)
    if container_edge?
      # Only kamal-proxy checks a target before it uses it.
      edge.publish(domain: hosts.first, upstream: upstream, health_check_path: app.health_check_path)
    else
      edge.publish_all(domains: hosts, upstream: upstream)
    end
  end

  def settle(hosts, upstream, error)
    there = begin
      hosts & edge.domains_on(upstream)
    rescue StandardError => e
      raise Unclear, "#{error.message}, and the edge could not be asked where traffic goes now (#{e.message})"
    end
    return if there.sort == hosts.sort
    raise error if there.empty?

    raise Unclear, "#{error.message}, and #{there.to_sentence} already moved while #{(hosts - there).to_sentence} did not"
  end
end
