class Edge
  # Publishes a domain on a host Caddy via its Admin API (wraps CaddyClient).
  class CaddyAdapter
    def initialize(server, client: nil)
      @server = server
      @client = client || CaddyClient.new(server)
    end

    def publish(domain:, upstream:)
      route = @client.upsert_route(domain: domain, upstream: upstream)
      { edge: "caddy", domain: domain, upstream: upstream,
        route_id: route["route_id"], action: route["action"] }
    end

    # An app's domain and every other hostname it serves, in one change: they all move,
    # or none does. Answers with the hostnames.
    def move_app(**where) = @client.move_app(**where)

    def app_now(**where) = @client.app_now(**where)

    def domains_on(upstream) = @client.domains_on(upstream)

    def unpublish(domain:)
      route = @client.remove_route(domain)
      { edge: "caddy", domain: domain, action: (route["action"] if route.respond_to?(:[])) || "removed" }
    end

    def maintenance(domain:, message:)
      @client.maintenance(domain: domain, message: message)
    end

    def live(domain:, upstream:, server_name: nil)
      arguments = { domain: domain, upstream: upstream }
      arguments[:server_name] = server_name if server_name.present?
      @client.live(**arguments)
    end
  end
end
