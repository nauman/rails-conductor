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
# tries again later. A deploy or rollback that starts after that look waits with its
# own route until this one is done (EdgeLock).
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
    if (app.routed_domains - [ app.domain.downcase ]).any?
      # The new one is written down at once: its route exists, whatever happens next.
      app.update_columns(routed_domain: App.routed_domain_list([ app.domain ], app.routed_domains))
      return app.route_domain!
    end

    app.record_route(status: "live", routed_domain: app.domain)
    DomainRouteJob.perform_later(app.id, dns_only: true)
  rescue StandardError => e
    # The traffic has moved already. What is only written down about it must not make
    # the deploy undo a release that is serving.
    Rails.logger.warn("[DomainRoute] could not record the route of app #{app.id}: #{e.class}: #{e.message}")
  end

  # May a deploy or a rollback point this route at the app? Unlike a saved domain, those
  # have always taken a hostname over from whatever served it, and an app that moves from
  # Kamal to Docker needs that. What they may not take is a route to a container that is
  # known to be another app's, or one that was refused when the domain was saved. And while
  # nobody knows what a domain that was saved belongs to, because the route job has not
  # looked or got no answer, only what that job may take, or one that serves nobody any more.
  def self.may_take?(app, route, ssh:) = new(app, ssh: ssh).may_take?(route)

  # That the domain belongs to something else, if that was the last answer about it. It
  # stands until there is another one, also while that is being asked for ("pending").
  # Asked anew: a deploy may have loaded the app before the answer was there.
  def self.refusal(app)
    status, detail = App.where(id: app.id).pick(:route_status, :route_detail)
    detail if %w[failed pending].include?(status) && detail.to_s.include?(Edge::KamalProxyAdapter::TAKEN)
  end

  # After a deploy: does the domain exist at all? One that points somewhere else is not
  # mentioned here. Behind a proxy that is right, and it would be said on every deploy.
  def self.note_missing_dns(app, dns: method(:dns_hint))
    return unless app.route_status == "live" && app.route_detail.nil?

    domain = app.domain
    hint = dns.call(app)
    return unless hint&.include?("has no DNS record")

    # Only onto the answer it belongs to: another one may have come in meanwhile.
    noted = app.while_domain_is(domain).where(route_status: "live", route_detail: nil).update_all(route_detail: hint)
    app.reload.broadcast_route if noted == 1
  end

  def initialize(app, ssh: nil, dns: nil)
    @app = app
    @ssh = ssh
    @dns = dns || self.class.method(:dns_hint)
  end

  def may_take?(route)
    return true if route.nil? || only_mine?(route)
    return false if refusal
    return dead?(route) if %w[pending failed].include?(App.where(id: @app.id).pick(:route_status))

    others = others_containers
    route.targets.none? do |target|
      host = target.split(":").first.to_s
      others.any? { |other| same_container?(host, other) }
    end
  end

  def call
    return record(nil) unless self.class.handles?(@app)
    return Result.new(:busy) if deploying?

    EdgeLock.hold(@app) { route_and_record }
  rescue EdgeLock::Busy
    Result.new(:busy)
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

  # Holding the lock. What went wrong is written down before it ends: a deploy that waited
  # for it asks whether the domain was refused.
  def route_and_record
    route
  rescue Edge::KamalProxyAdapter::NotAllowed => e
    record(:failed, e.message)
  rescue Edge::KamalProxyAdapter::Error, SshConnection::Refused => e
    # A server that did not answer has not taken its refusal back.
    record(:failed, refusal || explain(e.message))
  end

  def refusal = self.class.refusal(@app)

  # Holding the lock. A deploy that exists by the time the container was looked at may
  # have been replacing it, so what was seen then says nothing: that look comes last.
  def route
    @app.reload
    saved = @app.domain # an older record may have capitals in it; the proxy has none
    domain = saved.presence&.downcase
    previous = @app.routed_domains
    container = @app.container_id
    serving = domain && serving?
    return Result.new(:busy) if deploying?

    unless serving
      (previous - [ domain ]).each { |old| withdraw(old) }
      return record(nil, routed_domain: nil) unless domain

      return record(:waiting, "The app is not running. Its domain starts to work with the next deploy.",
                    routed_domain: (domain if previous.include?(domain)))
    end

    publish(domain, container)
    # Before anything else can fail: this route exists now, and so do the older ones.
    # One that nobody wrote down is one that nobody ever takes away. And the domain is no
    # longer refused, whatever becomes of the rest.
    @app.update_columns(routed_domain: App.routed_domain_list([ domain ], previous), route_detail: nil)
    now = App.where(id: @app.id).pick(:domain, :container_id)
    if now != [ saved, container ] || deploying?
      # A deploy or another save came in meanwhile, so this is not the last word.
      # Running again is, and until then no route may be left that nobody recorded.
      if now.first&.downcase != domain && previous.exclude?(domain)
        withdraw(domain)
        @app.update_columns(routed_domain: App.routed_domain_list(previous))
      end
      return Result.new(:busy)
    end

    (previous - [ domain ]).each { |old| withdraw(old) }
    record(:live, @dns.call(@app), routed_domain: domain)
  end

  def publish(domain, container)
    own_containers # asked for before the routes are read, not between that and the change
    edge.publish(domain: domain, upstream: "#{container}:#{@app.runtime_port}",
                 health_check_path: @app.health_check_path) { |route| route.nil? || only_mine?(route) }
  end

  # One whose container is gone altogether serves nobody. It was this app's domain, and a
  # deploy that came first has removed the container it was for.
  def withdraw(domain)
    own_containers
    edge.unpublish(domain: domain) { |route| only_mine?(route) || dead?(route) }
  end

  # A route of one hostname whose container is gone. The containers are listed after the
  # routes were read: one that started in between, with a route of its own, must not look
  # like one that is gone. And the route is read again after that: a site that was deployed
  # in between has a new container, and only the old one is gone. No answer raises.
  #
  # What is left is the moment between this second look and the proxy's own command. The
  # proxy cannot be told to change a route only if it is still the same.
  def dead?(route)
    return false unless route.hosts.one? && route.targets.any?

    ids, names = containers
    gone = route.targets.all? do |target|
      host = target.split(":").first.to_s
      host.match?(/\A\h{12,64}\z/) && names.exclude?(host) && ids.none? { |id| id.start_with?(host) }
    end
    gone && edge.route_for(route.hosts.first) == route
  end

  # Ids and names: a container may be called something that looks like an id.
  def containers
    res = ssh.execute_with_status("docker ps -a --no-trunc --format '{{.ID}} {{.Names}}'")
    raise Edge::KamalProxyAdapter::Error, "could not list the server's containers" unless res[:success]

    # The proxy itself runs in one, so none at all is an answer that got lost.
    listed = res[:output].to_s.lines.map(&:split).reject(&:empty?)
    raise Edge::KamalProxyAdapter::Error, "the server's list of containers came back empty" if listed.empty?

    [ listed.map(&:first), listed.flat_map { |_, names| names.to_s.split(",") } ]
  end

  # A route that serves other hostnames as well is left alone: a change to it, or its
  # end, is a change to theirs too.
  def only_mine?(route)
    route.hosts.one? && route.targets.any? && route.targets.all? do |target|
      host = target.split(":").first.to_s
      own_containers.any? { |own| same_container?(host, own) }
    end
  end

  # Docker's short form of an id counts. A name is never shortened, so half of one is
  # somebody else's.
  def same_container?(host, known)
    known == host || (host.match?(/\A\h{12,}\z/) && known.match?(/\A\h{64}\z/) && known.start_with?(host))
  end

  # Ids and names of the containers Conductor runs here for other apps.
  def others_containers
    res = ssh.execute_with_status("docker ps -a --no-trunc --filter label=conductor.infra_revision --format '{{.Label \"service\"}} {{.ID}} {{.Names}}'")
    raise Edge::KamalProxyAdapter::Error, "could not list the server's containers" unless res[:success]

    labelled = res[:output].to_s.lines.map(&:split).reject { |service, *| service == @app.resource_key }.flat_map { |_, *names| names }
    recorded = App.where(server_id: @app.server_id).where.not(id: @app.id).where.not(container_id: [ nil, "" ]).pluck(:container_id)
    labelled.flat_map { |names| names.split(",") } + recorded
  end

  # Ids and names of this app's containers, stopped ones too. The app's own label
  # decides (ADR 0006), and the recorded container for one made before labels. The
  # second label is Conductor's alone: a Kamal service may be called app-12 as well.
  def own_containers
    @own_containers ||= begin
      service = Shellwords.escape("label=service=#{@app.resource_key}")
      res = ssh.execute_with_status("docker ps -a --no-trunc --filter #{service} --filter label=conductor.infra_revision --format '{{.ID}} {{.Names}}'")
      raise Edge::KamalProxyAdapter::Error, "could not list the app's containers" unless res[:success]

      (res[:output].to_s.split(/[\s,]+/) << @app.container_id).compact_blank
    end
  end

  # Not running, and not there, are answers. A server that did not answer is not one, and
  # must not cost the app the route it has.
  def serving?
    return false if @app.container_id.blank?

    res = ssh.execute_with_status("docker inspect -f '{{.State.Running}}' #{Shellwords.escape(@app.container_id)}")
    answer = res[:output].to_s.strip
    return answer == "true" if res[:success] && %w[true false].include?(answer)
    return false if [ res[:stderr], res[:output] ].any? { |said| said.to_s.match?(/no such (object|container)/i) }

    raise Edge::KamalProxyAdapter::Error, "could not ask the server whether the app is running, so nothing was changed"
  end

  def deploying? = @app.deployments.in_progress.exists?

  def record(status, detail = nil, **values)
    @app.record_route(status: status&.to_s, detail: detail, **values)
    Result.new(status, detail)
  end

  def explain(message)
    return message unless message.match?(Edge::KamalProxyAdapter::UNHEALTHY)

    "The proxy did not get a healthy answer from the app at #{@app.health_check_path.presence || "/up"} " \
      "on port #{@app.runtime_port}. Set the app's health check path to one that answers 200. (#{message})"
  end

  def ssh = @ssh ||= SshConnection.new(@app.server)
  def edge = @edge ||= Edge.for(@app.server, ssh: ssh)
end
