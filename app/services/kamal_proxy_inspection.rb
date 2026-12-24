require "json"

# READ-ONLY look at a server's kamal-proxy: the container Docker is running, the
# image it came from, and the routes the proxy holds. Changes nothing.
#
# Routes are read from the proxy's own state file, not from `kamal-proxy list`:
# the state file is JSON in every version (v0.9 has no `list --json`), and it is
# the very file an image update must carry across, so reading it is reading what
# the update depends on.
class KamalProxyInspection
  CONTAINER = "kamal-proxy".freeze
  STATE_PATH = "/home/kamal-proxy/.config/kamal-proxy/kamal-proxy.state".freeze

  Route = Struct.new(:service, :hosts, :tls, :paths, :targets, keyword_init: true)

  Result = Struct.new(:ok, :error, :spec, :routes, :state_readable, keyword_init: true) do
    def ok? = ok

    def report
      spec.summary.merge(
        routes: routes.map(&:to_h),
        hosts: routes.flat_map(&:hosts).uniq,
        routes_readable: state_readable
      )
    end
  end

  MARK_CONTAINER = "__CONDUCTOR_KP_CONTAINER__".freeze
  MARK_IMAGE = "__CONDUCTOR_KP_IMAGE__".freeze
  MARK_STATE = "__CONDUCTOR_KP_STATE__".freeze
  NO_STATE = "__CONDUCTOR_KP_NO_STATE__".freeze

  def self.command(container = CONTAINER)
    <<~SH
      c=#{Shellwords.escape(container)}
      command -v docker >/dev/null 2>&1 || { echo "docker is not installed" >&2; exit 90; }
      echo #{MARK_CONTAINER}
      docker inspect "$c" || { echo "no $c container on this host" >&2; exit 91; }
      echo #{MARK_IMAGE}
      docker image inspect "$(docker inspect -f '{{.Image}}' "$c")" || exit 92
      echo #{MARK_STATE}
      docker exec "$c" cat #{STATE_PATH} 2>/dev/null || echo #{NO_STATE}
    SH
  end

  def initialize(server, ssh: nil, container: CONTAINER)
    @server = server
    @ssh = ssh || SshConnection.new(server)
    @container = container
  end

  def call
    res = @ssh.execute_with_status(self.class.command(@container))
    unless res[:success]
      detail = res[:stderr].to_s.strip.presence || @ssh.error.presence || "exit #{res[:exit_code]}"
      return Result.new(ok: false, error: detail)
    end

    self.class.parse(res[:stdout].to_s)
  rescue StandardError => e
    Result.new(ok: false, error: "#{e.class}: #{e.message}")
  end

  def self.parse(out)
    container_json = section(out, MARK_CONTAINER, MARK_IMAGE)
    image_json = section(out, MARK_IMAGE, MARK_STATE)
    state_raw = out.split(MARK_STATE, 2)[1].to_s.strip

    container = Array(JSON.parse(container_json)).first
    image = Array(JSON.parse(image_json)).first
    return Result.new(ok: false, error: "docker returned no container") unless container

    routes, readable = parse_state(state_raw)
    Result.new(ok: true, spec: KamalProxyRunSpec.new(container, image), routes: routes, state_readable: readable)
  rescue JSON::ParserError => e
    Result.new(ok: false, error: "could not parse docker's answer: #{e.message[0, 200]}")
  end

  def self.section(out, from, to)
    out.split(from, 2)[1].to_s.split(to, 2)[0].to_s
  end

  def self.parse_state(raw)
    return [ [], false ] if raw.empty? || raw.start_with?(NO_STATE)

    services = JSON.parse(raw)
    return [ [], false ] unless services.is_a?(Array)

    routes = services.map do |s|
      opts = s["options"] || {}
      Route.new(
        service: s["name"].to_s,
        hosts: Array(opts["hosts"]).map(&:to_s),
        tls: opts["tls_enabled"] == true,
        paths: Array(opts["path_prefixes"]),
        targets: Array(s["active_targets"]).size
      )
    end
    [ routes, true ]
  rescue JSON::ParserError
    [ [], false ]
  end
end
