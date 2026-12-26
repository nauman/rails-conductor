require "json"
require "shellwords"

class CaddyClient
  class Error < StandardError; end

  ROUTE_ID_PREFIX = "conductor-route-".freeze
  DEFAULT_HTTP_SERVER = "srv0".freeze

  # A fixed-port release stops the incumbent before the new container listens,
  # so for the length of a boot nothing accepts on the upstream port and Caddy
  # answered every request with 502 (inventlist.com, 2026-11-14, deployment
  # 629). Inside this window Caddy holds the request and redials instead. A
  # dial failure means the request was never sent, so the retry is safe for
  # every method. 60s stays under Cloudflare's 100s origin timeout; a boot
  # longer than that still fails, and the gap itself is closed only by a
  # start-before-stop cutover.
  UPSTREAM_TRY_DURATION = "60s".freeze
  UPSTREAM_TRY_INTERVAL = "500ms".freeze

  attr_reader :server

  def initialize(server, ssh_connection: nil)
    @server = server
    @ssh = ssh_connection || SshConnection.new(server)
  end

  def health_check
    fetch_config
    true
  rescue Error
    false
  end

  def fetch_config
    response = request_json("GET", "/config/")
    response.is_a?(Hash) ? response : {}
  end

  def snapshot_config
    {
      server_id: server.id,
      server_name: server.name,
      captured_at: Time.current.iso8601,
      config: fetch_config
    }
  end

  def fetch_managed_routes
    config = fetch_config
    http_servers(config).flat_map do |server_name, server_config|
      Array(server_config["routes"]).each_with_index.filter_map do |route, index|
        next unless managed_route?(route)

        summarize_route(route, server_name, index)
      end
    end
  end

  def fetch_routes
    config = fetch_config
    http_servers(config).flat_map do |server_name, server_config|
      Array(server_config["routes"]).each_with_index.flat_map do |route, index|
        summarize_route_hosts(route, server_name, index)
      end
    end
  end

  # Caddy is the source of truth for alternate hostnames: an app may have an
  # apex, www alias, or wildcard route without a separate App column for each.
  # During a candidate cutover, find every managed hostname still targeting the
  # incumbent loopback port so none remains on the superseded release.
  def managed_domains_for_upstream(upstreams)
    wanted = Array(upstreams).map { |upstream| normalize_upstream(upstream.to_s.strip) }
    fetch_managed_routes.filter_map do |route|
      route["domain"] if wanted.include?(route["upstream"])
    end.uniq
  end

  # Point several hostnames at one upstream with a single config load, which Caddy
  # applies as a whole or refuses as a whole.
  def move_routes(domains:, upstream:)
    config = fetch_config
    domains.each do |domain|
      server_name, = locate_route(config, domain)
      normalized = normalize_route_definition(domain: domain, upstream: upstream, server_name: server_name)
      validate_route!(normalized)
      config = place_route(config, normalized).first
    end
    load_config(config)
  end

  def upsert_route(route_definition)
    normalized = normalize_route_definition(route_definition)
    validate_route!(normalized)

    config, summary = place_route(fetch_config, normalized)
    load_config(config)
    summary
  end

  def remove_route(route_id_or_domain)
    config = fetch_config
    server_name, route, index = locate_route(config, route_id_or_domain)
    raise Error, "Managed route not found: #{route_id_or_domain}" unless route

    routes = config["apps"]["http"]["servers"][server_name]["routes"]
    routes.delete_at(index)
    load_config(config)

    summarize_route(route, server_name, index).merge("action" => "removed")
  end

  def maintenance(domain:, message:)
    upsert_route(domain: domain, upstream: "127.0.0.1:1", maintenance: true, message: message)
  end

  def live(domain:, upstream:, server_name: nil)
    upsert_route(domain: domain, upstream: upstream, server_name: server_name)
  end

  def validate_route(route_definition)
    normalized = normalize_route_definition(route_definition)
    validate_route!(normalized)

    {
      valid: true,
      route_id: normalized[:route_id],
      upstream: normalize_upstream(normalized[:upstream]),
      upstream_type: upstream_type_for(normalized[:upstream])
    }
  rescue Error => e
    { valid: false, error: e.message }
  end

  # Routes made here live in Caddy's memory. Started with `--resume`, Caddy reads the
  # last ones back; started on a Caddyfile it forgets them, at a reboot nobody links to
  # a route added weeks ago. Prints nothing when systemd does not run Caddy.
  SURVIVES_RESTART = <<~'SH'.freeze
    for unit in caddy caddy-api; do
      systemctl is-active --quiet "$unit" 2>/dev/null || continue
      started=$(systemctl show -p ExecStart "$unit" 2>/dev/null) || continue
      case "$started" in *--resume*) echo keeps ;; *ExecStart=*caddy*) echo forgets ;; esac
    done
  SH

  # What to tell the person, or nil when the routes are kept or nobody can tell.
  def restart_warning
    return unless server.ssh_configured?

    said = @ssh.execute_with_status(SURVIVES_RESTART)[:stdout].to_s.split
    return unless said.include?("forgets") && said.exclude?("keeps")

    "Caddy on #{server.name} starts from its Caddyfile, so a restart or reboot forgets this route. " \
      "It keeps routes when it is started with --resume, which is what the caddy-api service does on Debian and Ubuntu."
  end

  def fetch_certificate_status(domain)
    route = fetch_managed_routes.find { |entry| entry["domain"] == domain }

    {
      domain: domain,
      status: route ? "managed" : "unknown",
      tls_enabled: route ? route["tls_enabled"] : nil,
      message: route ? "Route is managed by Conductor; certificate visibility is not fully implemented yet." : "No managed route found."
    }
  end

  # Turn on Caddy on-demand TLS for a (usually wildcard) subject, gated by an
  # `ask` endpoint. This is what lets `*.my-app.com` subdomains each get their own
  # Let's Encrypt cert on first request WITHOUT a proxied wildcard at Cloudflare
  # (Enterprise-only) or a DNS-challenge wildcard cert.
  #
  # Two things are written into apps.tls.automation:
  #   • on_demand.permission — the ask gate (Caddy 2.8+ shape, `permission`
  #     module:http, NOT the pre-2.8 bare `ask` string). Caddy calls it before
  #     issuing any on-demand cert; a non-2xx refuses issuance.
  #   • a policy {subjects:[subject], on_demand:true} — scopes on-demand to this
  #     zone so a matching SNI is issued on demand instead of being pre-managed
  #     (a wildcard subject would otherwise force a DNS-challenge cert).
  #
  # Idempotent: re-running replaces this subject's policy rather than stacking a
  # duplicate, and preserves any OTHER apps' policies already on the box.
  #
  # BUT THE PERMISSION ENDPOINT IS GLOBAL AND THE POLICIES ARE NOT. Caddy has one
  # `on_demand.permission.endpoint` for the whole instance, so writing it for a new
  # zone re-points the issuance gate of every zone already using it. That happened:
  # enabling on-demand for a second zone silently pointed *.zone-a.example's gate at
  # another app's port, which answered 404/EOF for every name, and every subdomain
  # certificate was refused on a zone nobody had touched — weeks later, with the
  # previous certs still on disk making it look like it had always worked.
  #
  # So a differing endpoint is REFUSED rather than overwritten. `repoint_shared_gate`
  # is the deliberate escape hatch, for repairing a gate a previous overwrite broke.
  # The real fix is one ask endpoint that knows every zone; until that exists, the
  # honest behaviour is to say the box cannot serve two.
  def enable_on_demand_tls(subject:, ask_url:, repoint_shared_gate: false)
    subject = subject.to_s.strip.downcase
    ask_url = ask_url.to_s.strip
    raise Error, "Subject is required" if subject.blank?
    raise Error, "Subject contains whitespace" if subject.match?(/\s/)
    raise Error, "ask_url must be an http(s) URL" unless ask_url.match?(%r{\Ahttps?://}i)

    config = fetch_config
    config = {} unless config.is_a?(Hash)
    config["apps"] ||= {}
    tls = (config["apps"]["tls"] ||= {})
    automation = (tls["automation"] ||= {})

    existing_endpoint = automation.dig("on_demand", "permission", "endpoint").to_s
    if existing_endpoint.present? && existing_endpoint != ask_url && !repoint_shared_gate
      # Only ON-DEMAND policies depend on this gate, and a policy with NO subjects
      # is a catch-all that depends on it for every name — the first version listed
      # policies with on_demand false, dropped the catch-all entirely, and always
      # excluded the requested subject even when that subject was itself relying on
      # the existing endpoint. A wrong list is worse than none here: it is read as
      # "these are the zones I would break".
      on_demand_policies = Array(automation["policies"]).select { |p| p["on_demand"] }
      dependents = on_demand_policies.flat_map do |p|
        subjects = Array(p["subjects"])
        subjects.empty? ? [ "(catch-all policy: every name)" ] : subjects
      end
      raise Error,
            "#{server.name} already gates on-demand TLS through #{existing_endpoint}" \
            "#{" for #{dependents.join(', ')}" if dependents.any?}. Caddy has ONE permission " \
            "endpoint for the whole instance, so pointing it at #{ask_url} would stop those " \
            "zones issuing certificates. Serve every zone from one ask endpoint, or pass " \
            "repoint_shared_gate to move it deliberately."
    end

    automation["on_demand"] = {
      "permission" => { "module" => "http", "endpoint" => ask_url }
    }

    policies = Array(automation["policies"])
    policies.reject! { |p| Array(p["subjects"]).map { |s| s.to_s.downcase } == [ subject ] }
    policies.unshift({ "subjects" => [ subject ], "on_demand" => true })
    automation["policies"] = policies

    load_config(config)

    {
      "subject" => subject,
      "ask_url" => ask_url,
      "on_demand" => true,
      "server_name" => server.name
    }
  end

  private

  # The config with the route in it, and what was done.
  def place_route(config, normalized)
    config = ensure_http_server(config, normalized[:server_name] || DEFAULT_HTTP_SERVER)
    server_name = normalized[:server_name] || resolve_http_server_name(config)
    routes = config.dig("apps", "http", "servers", server_name, "routes") || []
    route = build_route(normalized)

    # Adopt a legacy route by hostname when it has no @id. Appending a new
    # route beside an earlier host match leaves the old route effective because
    # Caddy evaluates routes in order; that creates a false-green postcondition.
    existing_index = routes.index do |entry|
      entry["@id"] == route["@id"] || route_hosts(entry).include?(normalized[:domain])
    end
    if existing_index
      routes[existing_index] = route
      action = "updated"
    else
      routes << route
      action = "created"
    end

    config["apps"]["http"]["servers"][server_name]["routes"] = routes
    [ config, summarize_route(route, server_name, existing_index || routes.length - 1).merge("action" => action) ]
  end

  def http_servers(config)
    config.dig("apps", "http", "servers") || {}
  end

  def resolve_http_server_name(config)
    http_servers(config).keys.first || DEFAULT_HTTP_SERVER
  end

  def ensure_http_server(config, server_name)
    config = {} unless config.is_a?(Hash)
    config["apps"] ||= {}
    config["apps"]["http"] ||= {}
    config["apps"]["http"]["servers"] ||= {}
    config["apps"]["http"]["servers"][server_name] ||= {
      "listen" => [":80", ":443"],
      "routes" => []
    }
    config["apps"]["http"]["servers"][server_name]["routes"] ||= []
    config
  end

  def managed_route?(route)
    route.is_a?(Hash) && route["@id"].to_s.start_with?(ROUTE_ID_PREFIX)
  end

  def summarize_route(route, server_name, index)
    proxy = Array(route["handle"]).find { |entry| entry["handler"] == "reverse_proxy" } || {}
    upstream = Array(proxy["upstreams"]).first || {}
    host_match = Array(route["match"]).find { |entry| entry.key?("host") } || {}
    domain = Array(host_match["host"]).first

    {
      "route_id" => route["@id"],
      "domain" => domain,
      "upstream" => upstream["dial"],
      "upstream_type" => upstream["dial"].to_s.start_with?("unix//") ? "socket" : "tcp",
      "tls_enabled" => route.fetch("terminal", true),
      "server_name" => server_name,
      "route_index" => index
    }
  end

  def summarize_route_hosts(route, server_name, route_index)
    proxy = Array(route["handle"]).find { |entry| entry["handler"] == "reverse_proxy" } || {}
    upstream = Array(proxy["upstreams"]).first || {}
    host_match = Array(route["match"]).find { |entry| entry.key?("host") } || {}
    Array(host_match["host"]).map do |domain|
      {
        "route_id" => route["@id"],
        "domain" => domain,
        "upstream" => upstream["dial"],
        "server_name" => server_name,
        "route_index" => route_index
      }
    end
  end

  def route_hosts(route)
    host_match = Array(route["match"]).find { |entry| entry.key?("host") } || {}
    Array(host_match["host"])
  end

  def locate_route(config, route_id_or_domain)
    http_servers(config).each do |server_name, server_config|
      Array(server_config["routes"]).each_with_index do |route, index|
        next unless managed_route?(route)
        return [server_name, route, index] if route["@id"] == route_id_or_domain || route_domain(route) == route_id_or_domain
      end
    end

    [nil, nil, nil]
  end

  def route_domain(route)
    host_match = Array(route["match"]).find { |entry| entry.key?("host") } || {}
    Array(host_match["host"]).first
  end

  def normalize_route_definition(route_definition)
    route_definition = route_definition.to_h.transform_keys(&:to_sym)
    domain = route_definition[:domain].to_s.strip.downcase
    upstream = route_definition[:upstream].to_s.strip

    {
      domain: domain,
      upstream: upstream,
      route_id: route_definition[:route_id].presence || route_id_for(domain),
      server_name: route_definition[:server_name],
      tls_enabled: route_definition.key?(:tls_enabled) ? route_definition[:tls_enabled] : true,
      maintenance: route_definition[:maintenance] == true,
      message: route_definition[:message].to_s
    }
  end

  def validate_route!(route_definition)
    raise Error, "Domain is required" if route_definition[:domain].blank?
    raise Error, "Upstream is required" if route_definition[:upstream].blank?
    raise Error, "Domain contains whitespace" if route_definition[:domain].match?(/\s/)

    upstream = route_definition[:upstream]
    tcp_like = upstream.include?(":") && !upstream.start_with?("/")
    socket_like = upstream.start_with?("/")

    raise Error, "Upstream must be host:port or an absolute socket path" unless tcp_like || socket_like
  end

  def build_route(route_definition)
    upstream = normalize_upstream(route_definition[:upstream])

    return {
      "@id" => route_definition[:route_id],
      "match" => [ { "host" => [ route_definition[:domain] ] } ],
      "handle" => [ { "handler" => "static_response", "status_code" => "503", "body" => route_definition[:message] } ],
      "terminal" => true
    } if route_definition[:maintenance]

    proxy_handler = {
      "@id" => "#{route_definition[:route_id]}-proxy",
      "handler" => "reverse_proxy",
      "upstreams" => [ { "dial" => upstream } ],
      "load_balancing" => {
        "try_duration" => UPSTREAM_TRY_DURATION,
        "try_interval" => UPSTREAM_TRY_INTERVAL
      }
    }

    if upstream.start_with?("unix//")
      proxy_handler["headers"] = {
        "request" => {
          "set" => {
            "Host" => [ "localhost" ]
          }
        }
      }
    end

    {
      "@id" => route_definition[:route_id],
      "match" => [ { "host" => [ route_definition[:domain] ] } ],
      "handle" => [ proxy_handler ],
      "terminal" => route_definition[:tls_enabled]
    }
  end

  def normalize_upstream(upstream)
    upstream.start_with?("/") ? "unix//#{upstream}" : upstream
  end

  def upstream_type_for(upstream)
    upstream.start_with?("/") ? "socket" : "tcp"
  end

  def route_id_for(domain)
    # A wildcard (`*.my-app.com`) and its apex (`my-app.com`) slug to the same string
    # once the `*.` is stripped, which would make one route overwrite the other.
    # Prefix wildcards so apex + wildcard are DISTINCT routes for the same app.
    wildcard = domain.to_s.start_with?("*.")
    slug = domain.gsub(/[^a-z0-9]+/, "-").gsub(/^-|-$/, "")
    slug = "wildcard-#{slug}" if wildcard
    "#{ROUTE_ID_PREFIX}#{slug}"
  end

  def load_config(config)
    request_raw("POST", "/load", body: config)
    true
  end

  def request_json(method, path, body: nil)
    output = request_raw(method, path, body: body)
    return {} if output.blank?

    JSON.parse(output)
  rescue JSON::ParserError => e
    raise Error, "Invalid JSON from Caddy Admin API: #{e.message}"
  end

  def request_raw(method, path, body: nil)
    raise Error, "Server SSH is not configured" unless server.ssh_configured?

    result = @ssh.execute_with_status(build_curl_command(method, path, body: body))
    return result[:stdout].presence || result[:output].to_s if result[:success]

    raise Error, @ssh.error.presence || result[:stderr].presence || "Caddy request failed"
  end

  def build_curl_command(method, path, body: nil)
    url = "http://127.0.0.1:#{server.caddy_admin_port}#{path}"
    curl = +"curl -fsS -X #{Shellwords.escape(method)} #{Shellwords.escape(url)}"

    return curl unless body

    payload = Shellwords.escape(JSON.generate(body))
    "#{curl} -H #{Shellwords.escape('Content-Type: application/json')} --data-binary #{payload}"
  end
end
