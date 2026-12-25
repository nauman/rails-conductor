require "resolv"

# Points an app's domain at its running container, on a server whose edge is
# kamal-proxy, without a deploy. Before this, saving a domain changed a record and
# nothing else until the next deploy.
#
# kamal-proxy gets the certificate itself (Let's Encrypt) on the first HTTPS request,
# so a route may be made before the DNS record exists.
#
# WHAT IT WILL NOT DO. A hostname that the proxy already sends to something that is
# not this app is left alone: the proxy would accept the change, and the other site
# would go dark. The same rule decides whether the app's previous domain may be
# taken away.
#
# Never during a deploy: the deploy moves the route itself, and pointing it at the
# container that is on its way out would undo that. #call says :busy, and the job
# tries again later.
class DomainRoute
  Result = Struct.new(:status, :detail) do
    def ok? = status == :live
    def busy? = status == :busy
  end

  # Whether Conductor makes routes for this app outside a deploy. Kamal and native
  # apps have their own way to do it, and a host Caddy is run by its operator.
  def self.handles?(app)
    app.docker? && app.server&.edge_type == "kamal_proxy" && app.server.ssh_configured?
  end

  # A deploy has just published the app's domain. If another domain was routed before,
  # its route still has to go, and that is this class's work.
  def self.deployed!(app)
    return unless handles?(app) && app.domain.present?
    return app.route_domain! if app.routed_domain.present? && app.routed_domain != app.domain

    app.record_route(status: "live", routed_domain: app.domain)
    DomainRouteJob.perform_later(app.id, dns_only: true)
  end

  # After a deploy: does the domain exist at all? One that points somewhere else is not
  # mentioned here. Behind a proxy that is right, and it would be said on every deploy.
  def self.note_missing_dns(app, dns: method(:dns_hint))
    return unless app.route_status == "live" && app.route_detail.nil?

    domain = app.domain
    hint = dns.call(app)
    return unless hint&.include?("has no DNS record") && app.reload.domain == domain && app.route_status == "live"

    app.record_route(status: "live", detail: hint)
  end

  def initialize(app, ssh: nil, dns: nil)
    @app = app
    @ssh = ssh
    @dns = dns || self.class.method(:dns_hint)
  end

  def call
    return record(nil) unless self.class.handles?(@app)
    return Result.new(:busy) if deploying?

    domain = @app.domain.presence
    previous = @app.routed_domain.presence
    container = @app.container_id
    unless domain && serving?
      withdraw(previous) if previous != domain
      return record(nil, routed_domain: nil) unless domain

      return record(:waiting, "The app is not running. Its domain starts to work with the next deploy.",
                    routed_domain: (previous if previous == domain))
    end

    publish(domain, container)
    now = App.where(id: @app.id).pick(:domain, :container_id)
    if now != [ domain, container ] || deploying?
      # A deploy or another save came in meanwhile, so this is not the last word.
      # Running again is, and until then no route may be left that nobody recorded.
      withdraw(domain) if now.first != domain && domain != previous
      return Result.new(:busy)
    end

    withdraw(previous) if previous && previous != domain
    record(:live, @dns.call(@app), routed_domain: domain)
  rescue Taken => e
    record(:failed, e.message)
  rescue Edge::KamalProxyAdapter::Error, SshConnection::Refused => e
    record(:failed, explain(e.message))
  end

  # Where the domain points now, in words a person can act on. nil: nothing to say.
  def self.dns_hint(app, resolver: Resolv::DNS.new.tap { |r| r.timeouts = 2 })
    ip = app.server&.ip_address
    return if app.domain.blank? || ip.blank? || app.domain.start_with?("*")

    found = resolver.getaddresses(app.domain).map(&:to_s)
    return if found.include?(ip)
    return "#{app.domain} has no DNS record yet. Add an A record that points to #{ip}." if found.empty?

    "#{app.domain} points to #{found.first(2).to_sentence}, not to this server (#{ip}). " \
      "That is right if a proxy such as Cloudflare is in front; otherwise change its A record to #{ip}."
  rescue StandardError
    nil
  ensure
    resolver.close if resolver.respond_to?(:close)
  end

  private

  class Taken < StandardError; end

  def publish(domain, container)
    raise Taken, "#{domain} is already used by something else on this server, so it was left as it is." unless free_or_mine?(domain)

    edge.publish(domain: domain, upstream: "#{container}:#{@app.runtime_port}", health_check_path: @app.health_check_path)
  end

  # A route that serves other hostnames as well stays: taking it away takes them too.
  def withdraw(domain)
    return if domain.nil?

    route = edge.route_for(domain)
    edge.unpublish(domain: domain) if route && route.hosts.one? && mine?(route)
  end

  def free_or_mine?(domain)
    route = edge.route_for(domain)
    route.nil? || (route.hosts.one? && mine?(route))
  end

  def mine?(route)
    route.targets.any? && route.targets.all? do |target|
      host = target.split(":").first.to_s
      own_containers.any? { |own| own == host || (host.length >= 12 && own.start_with?(host)) }
    end
  end

  # Ids and names of this app's containers, stopped ones too. The app's own label
  # decides (ADR 0006), and the recorded container for one made before labels.
  def own_containers
    @own_containers ||= begin
      service = Shellwords.escape("label=service=#{@app.resource_key}")
      res = ssh.execute_with_status("docker ps -a --no-trunc --filter #{service} --format '{{.ID}} {{.Names}}'")
      raise Edge::KamalProxyAdapter::Error, "could not list the app's containers" unless res[:success]

      (res[:output].to_s.split(/[\s,]+/) << @app.container_id).compact_blank
    end
  end

  def serving?
    return false if @app.container_id.blank?

    res = ssh.execute_with_status("docker inspect -f '{{.State.Running}}' #{Shellwords.escape(@app.container_id)}")
    res[:success] && res[:output].to_s.strip == "true"
  end

  def deploying? = @app.deployments.in_progress.exists?

  def record(status, detail = nil, **values)
    @app.record_route(status: status&.to_s, detail: detail, **values)
    Result.new(status, detail)
  end

  def explain(message)
    return message unless message.match?(/healthy|timed? ?out/i)

    "The proxy did not get a healthy answer from the app at #{@app.health_check_path.presence || "/up"} " \
      "on port #{@app.runtime_port}. Set the app's health check path to one that answers 200. (#{message})"
  end

  def ssh = @ssh ||= SshConnection.new(@app.server)
  def edge = @edge ||= Edge.for(@app.server, ssh: ssh)
end
