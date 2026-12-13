# Call a PRIVATE app's HTTP endpoint from its own server, over Conductor's SSH
# identity: curl to 127.0.0.1:<published port>. This is how a client with
# Conductor access (an agent on another machine) reaches a service that has no
# domain and binds loopback only (App#host_port_flags) — no SSH key, no public
# port, no tunnel.
#
# Deliberately narrow: docker apps with NO domain only (a public app is reached
# through its domain), GET or POST only, a plain path, a JSON body. Nothing the
# caller sends reaches the shell unescaped: the path is allowlisted and the body
# travels base64-encoded.
class PrivateHttpAppTool
  include ActorScoped

  METHODS = %w[GET POST].freeze
  # Path and optional query: unreserved URL characters plus / ? = & % only.
  PATH_RE = %r{\A/[A-Za-z0-9._~/-]*(\?[A-Za-z0-9._~=&%-]*)?\z}
  MAX_BODY = 64 * 1024
  MAX_OUTPUT = 64 * 1024
  DEFAULT_TIMEOUT = 60
  MAX_TIMEOUT = 180
  STATUS_MARKER = "__CONDUCTOR_HTTP_STATUS__"

  def initialize(user:)
    @user = user
  end

  def call(input)
    app = find_app(input)
    return Result.fail("App not found: #{input['app_id'] || input['app_name']}") unless app
    return Result.fail("App '#{app.name}' has no server with SSH configured.") unless app.server&.ssh_configured?
    return Result.fail("private_http is for docker apps (#{app.name} is #{app.deploy_method}).") unless app.docker?
    if app.domain.present?
      return Result.fail("#{app.name} is public at #{app.domain}; call it there. private_http is for apps with no domain.")
    end
    return Result.fail("#{app.name} publishes no port, so there is nothing on loopback to call.") if app.published_port.blank?

    http_method = (input["method"].presence || "GET").to_s.upcase
    return Result.fail("method must be GET or POST.") unless METHODS.include?(http_method)

    path = input["path"].to_s
    unless path.match?(PATH_RE)
      return Result.fail("Invalid path '#{path[0, 200]}'. Give a plain path starting with / (letters, digits, . _ ~ - /, optional ?query).")
    end

    body = encode_body(input["body"])
    return Result.fail("body must be a JSON object, array or string.") if body == :invalid
    return Result.fail("body is over #{MAX_BODY} bytes.") if body && body.bytesize > MAX_BODY
    return Result.fail("A GET takes no body.") if body && http_method == "GET"

    timeout = input["timeout"].to_i
    timeout = DEFAULT_TIMEOUT unless timeout.positive?
    timeout = [ timeout, MAX_TIMEOUT ].min

    command = curl_command(app, http_method, path, body, timeout)
    res = SshConnection.new(app.server).execute_with_status(command)
    raw = res[:stdout].to_s
    response_body, status = split_status(raw)

    Result.ok({
      app:       app.name,
      method:    http_method,
      path:      path,
      ok:        res[:success] && status.to_i.between?(200, 299),
      status:    status&.to_i,
      exit_code: res[:exit_code],
      body:      truncate(response_body),
      error:     (res[:stderr].to_s.strip.presence unless res[:success]),
      message:   message(app, http_method, path, res, status),
      _organization: app.organization || app.server&.organization
    })
  end

  private

  def encode_body(body)
    case body
    when nil, "" then nil
    when String then body
    when Hash, Array then body.to_json
    else :invalid
    end
  end

  # Every interpolated value is either a validated constant, an integer, the
  # allowlisted path, or base64 (A-Z a-z 0-9 + / =), so nothing can break out
  # of the quoting.
  def curl_command(app, http_method, path, body, timeout)
    url = "http://127.0.0.1:#{app.published_port.to_i}#{path}"
    curl = "curl -sS -m #{timeout.to_i} -X #{http_method} -w '\\n#{STATUS_MARKER}%{http_code}' '#{url}'"
    return curl unless body

    b64 = Base64.strict_encode64(body)
    "printf %s '#{b64}' | base64 -d | #{curl} -H 'Content-Type: application/json' --data-binary @-"
  end

  def split_status(raw)
    idx = raw.rindex(STATUS_MARKER)
    return [ raw, nil ] unless idx

    [ raw[0...idx].chomp, raw[(idx + STATUS_MARKER.length)..].to_s.strip.presence ]
  end

  def message(app, http_method, path, res, status)
    if !res[:success]
      "Could not reach #{app.name} on 127.0.0.1:#{app.published_port} (curl exit #{res[:exit_code] || '?'}) — is it deployed and up?"
    else
      "#{http_method} #{path} on #{app.name} returned HTTP #{status || '?'}."
    end
  end

  def truncate(str)
    return str if str.length <= MAX_OUTPUT
    "#{str[0, MAX_OUTPUT]}\n… (truncated #{str.length - MAX_OUTPUT} more chars)"
  end
end
