require "digest"
require "shellwords"

class Edge
  # Publishes a domain on a kamal-proxy box via its CLI — INSTANT cut-over.
  # kamal-proxy routes by Host header, so `kamal-proxy deploy <service> --host
  # <domain> --target <upstream>` registers the route immediately, no redeploy.
  # (The declarative alternative — letting the app's deploy.yml `proxy.host`
  # register the route on its next deploy — is deploy-timed; this primitive flips
  # it now, which is what a transfer's edge phase needs.) The <service> is a
  # stable key derived from the host. Runs over SSH on the target box.
  class KamalProxyAdapter
    class Error < StandardError; end
    # The block given to #publish said that the hostname is not the caller's.
    class NotAllowed < Error; end

    TAKEN = "is already used by something else on this server".freeze

    PROXY_CONTAINER = "kamal-proxy".freeze

    def initialize(server, ssh: nil, service: nil)
      @server = server
      @ssh = ssh || SshConnection.new(server)
      @service = service
    end

    # One route as the proxy lists it.
    Route = Struct.new(:service, :hosts, :targets, keyword_init: true)

    # health_check_path: the proxy moves traffic only to a target that answers 200
    # there. Its own default is /up, which only a Rails app is sure to have. It is still
    # the second try: a path that redirects, or that this release does not have yet, is
    # no reason to refuse one the proxy took before the path was passed on.
    #
    # With a block, the route that has the hostname now (or nil) is given to it, and
    # only a true answer lets the change through. It is the same listing that decides
    # which service is replaced, so nothing can come in between the two.
    def publish(domain:, upstream:, health_check_path: nil, &allowed)
      svc = service_for(domain, &allowed)
      begin
        deploy!(svc, domain, upstream, health_check_path)
      rescue Error => e
        raise unless health_check_path.present? && health_check_path != DEFAULT_PATH && e.message.match?(UNHEALTHY)

        begin
          deploy!(svc, domain, upstream, nil)
        rescue Error
          raise e
        end
      end
      { edge: "kamal_proxy", domain: domain, upstream: upstream, service: svc, applied_by: "kamal-proxy" }
    end

    # What #publish would refuse, asked before anything is stopped for it.
    def check!(domain:, &allowed) = service_for(domain, &allowed)

    # With a block, as for #publish; without a route or a true answer nothing happens.
    def unpublish(domain:)
      if block_given?
        route = route_for(domain)
        return unless route && yield(route)
        svc = route.service
      else
        svc = service_for(domain)
      end
      run!("docker exec #{PROXY_CONTAINER} kamal-proxy remove #{esc(svc)}", "unpublish #{domain}")
      { edge: "kamal_proxy", domain: domain, service: svc, applied_by: "kamal-proxy" }
    end

    DEFAULT_PATH = "/up".freeze
    UNHEALTHY = /healthy|timed? ?out/i

    # The route that serves this hostname now, or nil. Raises when the proxy cannot be
    # asked: "no route" and "no answer" lead to opposite decisions.
    def route_for(domain)
      wanted = domain.to_s.downcase
      routes.find { |route| route.hosts.include?(wanted) }
    end

    def domains_on(upstream)
      routes.select { |route| route.targets == [ upstream ] }.flat_map(&:hosts)
    end

    private

    # What the proxy serves now. The command is `ls`, NOT `list` — same spelling
    # StrayProxyCleaner uses. Its output carries ANSI colour and a header row, both of
    # which must be stripped or the header parses as a route.
    def routes
      res = @ssh.execute_with_status("docker exec #{PROXY_CONTAINER} kamal-proxy ls 2>/dev/null")
      raise Error, "could not read the current routes from kamal-proxy" unless res[:success]

      res[:output].to_s.gsub(/\e\[[0-9;]*m/, "").lines.filter_map do |line|
        next if line.match?(/\A\s*Service\s+Host\s/) # header

        # Newer versions have a Path column between the host and the target.
        service, hosts, *rest = line.strip.split(/\s+/)
        next if hosts.blank?

        target = rest.find { |field| !field.start_with?("/") }
        Route.new(service: service, hosts: hosts.downcase.split(","), targets: target.to_s.split(","))
      end
    end

    def deploy!(service, domain, upstream, path)
      check = " --health-check-path #{esc(path)}" if path.present?
      run!("docker exec #{PROXY_CONTAINER} kamal-proxy deploy #{esc(service)} " \
           "--host #{esc(domain)} --target #{esc(upstream)} --tls#{check}", "publish #{domain}")
    end

    # kamal-proxy's route key. Order matters:
    #
    #   1. an explicitly injected service, when the caller knows it;
    #   2. the service that ALREADY serves this host on the live proxy;
    #   3. a key derived from the host.
    #
    # Step 2 is not a nicety. A route created by `kamal deploy` is keyed on the
    # kamal service + role (e.g. "myapp-web"), not on the host. Publishing the
    # same host under a derived key ("myapp-com") leaves TWO services claiming
    # one hostname instead of replacing the stale one — which is how you turn a
    # 502 into an intermittent 502.
    def service_for(domain)
      return @service if @service.present?

      wanted = domain.to_s.downcase
      # FAIL CLOSED. If the proxy could not be queried we do NOT know whether a
      # route already owns this host, and publishing under a derived key would
      # create a SECOND service claiming it — split, intermittent traffic, which
      # is harder to diagnose than a clean failure.
      current = begin
        routes
      rescue StandardError => e
        raise Error, "#{e.message}, so the service key for #{domain} is unknown; " \
                     "refusing to publish and risk a duplicate route"
      end
      if block_given? && !yield(current.find { |route| route.hosts.include?(wanted) })
        raise NotAllowed, "#{domain} #{TAKEN}, so it was left as it is."
      end

      existing = current.find { |route| route.hosts == [ wanted ] }
      existing&.service || derived_service(wanted, current)
    end

    # a.b.example.com and a-b.example.com give the same key, and so do *.example.com and
    # example.com. So only one of each pair gets the plain key: two apps that publish at
    # the same moment do not see each other. And a key that serves another hostname, from
    # before that or from somebody else, would be taken from it. No plain key has two
    # dashes together, so none is ever equal to one of these.
    def derived_service(domain, current)
      key = domain.gsub(/[^a-z0-9]+/, "-").gsub(/\A-+|-+\z/, "")
      plain = domain.match?(/\A[a-z0-9.]+\z/) && current.none? { |route| route.service == key }
      return key if plain

      key = "#{key}--#{Digest::SHA256.hexdigest(domain).first(8)}"
      return key if current.none? { |route| route.service == key }

      raise NotAllowed, "#{domain} needs the service name #{key}, which #{TAKEN}, so it was left as it is."
    end

    def esc(str) = Shellwords.escape(str.to_s)

    def run!(cmd, what)
      res = @ssh.execute_with_status(cmd)
      return res if res[:success]

      raise Error, "kamal-proxy #{what} failed: #{(res[:stderr].presence || res[:output]).to_s.strip[0, 200]}"
    end
  end
end
