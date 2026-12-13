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
  # Bytes curl may write to the server's temp file; only MAX_OUTPUT come back.
  MAX_DOWNLOAD = 10 * 1024 * 1024
  DEFAULT_TIMEOUT = 60
  # Below Conductor's proxy response_timeout (120s) with room for SSH, so a
  # caller never sees a 504 while a POST is still running.
  MAX_TIMEOUT = 100
  # Exit code when the request body cannot be decoded: curl is never run.
  DECODE_FAILED = 90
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

    body = input.key?("body") ? encode_body(input["body"]) : nil
    return Result.fail("body must be a JSON object, array, string, number or boolean.") if body == :invalid
    return Result.fail("body is over #{MAX_BODY} bytes.") if body && body.bytesize > MAX_BODY
    return Result.fail("A GET takes no body.") if body && http_method == "GET"

    timeout = input["timeout"].to_i
    timeout = DEFAULT_TIMEOUT unless timeout.positive?
    timeout = [ timeout, MAX_TIMEOUT ].min

    command = curl_command(app, http_method, path, body, timeout)
    res = SshConnection.new(app.server).execute_with_status(command)
    response_body, status, bytes = split_status(res[:stdout].to_s)
    truncated = bytes.to_i > response_body.bytesize

    Result.ok({
      app:       app.name,
      method:    http_method,
      path:      path,
      ok:        res[:success] && status.to_i.between?(200, 299),
      status:    status&.to_i,
      exit_code: res[:exit_code],
      body:      response_body,
      truncated: truncated,
      bytes:     bytes&.to_i,
      error:     (res[:stderr].to_s.strip.presence unless res[:success]),
      body_sent: (res[:exit_code] != DECODE_FAILED),
      message:   message(app, http_method, path, res, status),
      _organization: app.organization || app.server&.organization
    })
  end

  private

  # Every body is sent as JSON: a string becomes a JSON string, so "hello" and
  # "true" arrive as the strings they are.
  def encode_body(body)
    case body
    when Hash, Array, String, Numeric, true, false then body.to_json
    else :invalid
    end
  end

  # A POSIX sh script, run by the SSH user's shell. Every interpolated value is a
  # validated constant, an integer, the allowlisted path, or base64
  # (A-Z a-z 0-9 + / =), so nothing can break out of the quoting.
  #
  # - The body is decoded to a file FIRST; if that fails curl never runs, so a
  #   POST can never go out empty.
  # - curl ignores ~/.curlrc (-q, which must come first) and every proxy setting
  #   (--noproxy '*'): the request goes to loopback and nowhere else.
  # - The response lands in a temp file, capped at MAX_DOWNLOAD, and only the
  #   first MAX_OUTPUT bytes come back over SSH, followed by the status and size.
  def curl_command(app, http_method, path, body, timeout)
    url = "http://127.0.0.1:#{app.published_port.to_i}#{path}"
    curl = [
      "curl -q -sS --noproxy '*' -m #{timeout.to_i} --max-filesize #{MAX_DOWNLOAD}",
      "-o \"$o\" -w '%{http_code}' -X #{http_method}"
    ]
    curl << "-H 'Content-Type: application/json' --data-binary @\"$b\"" if body
    curl << "'#{url}'"

    lines = [
      "b=$(mktemp) && o=$(mktemp) || exit 91",
      "trap 'rm -f \"$b\" \"$o\"' EXIT"
    ]
    if body
      lines << "printf %s '#{Base64.strict_encode64(body)}' | base64 -d > \"$b\" || " \
               "{ echo 'could not decode the request body; nothing was sent' >&2; exit #{DECODE_FAILED}; }"
    end
    lines += [
      "code=$(#{curl.join(' ')})",
      "rc=$?",
      "head -c #{MAX_OUTPUT} \"$o\"",
      "printf '\\n#{STATUS_MARKER}%s %s' \"$code\" \"$(wc -c < \"$o\" | tr -d ' ')\"",
      "exit $rc"
    ]
    lines.join("\n")
  end

  def split_status(raw)
    idx = raw.rindex(STATUS_MARKER)
    return [ raw, nil, nil ] unless idx

    status, bytes = raw[(idx + STATUS_MARKER.length)..].to_s.split
    [ raw[0...idx].delete_suffix("\n"), status.presence, bytes ]
  end

  def message(app, http_method, path, res, status)
    if res[:exit_code] == DECODE_FAILED
      "The request body could not be decoded on #{app.server.name}; nothing was sent."
    elsif !res[:success]
      "Could not reach #{app.name} on 127.0.0.1:#{app.published_port} (curl exit #{res[:exit_code] || '?'}) — is it deployed and up?"
    else
      "#{http_method} #{path} on #{app.name} returned HTTP #{status || '?'}."
    end
  end
end
