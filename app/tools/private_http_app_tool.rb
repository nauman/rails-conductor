# Call a PRIVATE app's HTTP endpoint from its own server, over Conductor's SSH
# identity: curl to 127.0.0.1:<published port>. This is how a client with
# Conductor access (an agent on another machine) reaches a service that has no
# domain and binds loopback only (App#host_port_flags) — no SSH key, no public
# port, no tunnel.
#
# Deliberately narrow: docker apps with NO domain only (a public app is reached
# through its domain), GET or POST only, a plain path, a JSON body. Nothing the
# caller sends reaches the shell unescaped: the path is allowlisted and the body
# travels base64-encoded. Bodies and query values never reach the audit log
# (McpCall reads .audit_arguments / .audit_result).
class PrivateHttpAppTool
  include ActorScoped

  METHODS = %w[GET POST].freeze
  # Path and optional query: unreserved URL characters plus / ? = & % only.
  PATH_RE = %r{\A/[A-Za-z0-9._~/-]*(\?[A-Za-z0-9._~=&%-]*)?\z}
  MAX_BODY = 64 * 1024
  MAX_OUTPUT = 64 * 1024
  # Most bytes curl may write to the server's temp file, enforced by ulimit
  # whatever the curl version. ulimit -f counts 1024-byte blocks in bash and
  # 512 in dash, so the limit is set in KiB: at most this, at least half of it.
  # Only MAX_OUTPUT bytes come back.
  MAX_DOWNLOAD = 10 * 1024 * 1024
  DEFAULT_TIMEOUT = 60
  # Below Conductor's proxy response_timeout (120s) with room for SSH, so a
  # caller never sees a 504 while a POST is still running.
  MAX_TIMEOUT = 100
  # Script exits before curl runs: no temp files, body not decodable.
  NO_TEMP = 91
  DECODE_FAILED = 90
  NO_BASE64 = 92
  NOT_RUN = [ NO_TEMP, DECODE_FAILED, NO_BASE64 ].freeze
  # SshConnection errors raised before the command could start.
  SSH_NOT_STARTED = /\A(Authentication failed|Connection refused|Connection timed out|Could not resolve hostname|No SSH key|No IP address)/
  # curl exit codes that mean no request reached the app.
  CURL_NOT_SENT = [ 6, 7 ].freeze # could not resolve / could not connect
  STATUS_MARKER = "__CONDUCTOR_HTTP__"

  def initialize(user:)
    @user = user
  end

  # What the audit log keeps of the call's input: no body, no query values.
  def self.audit_arguments(args)
    args = args.dup
    args["body"] = "[OMITTED #{args['body'].to_json.bytesize} bytes]" if args.key?("body")
    args["path"] = strip_path_query(args["path"]) if args.key?("path")
    args
  end

  # What the audit log keeps of the result: status and sizes, not the body.
  def self.audit_result(value)
    return value unless value.is_a?(Hash)

    value.merge(body: "[OMITTED]", path: strip_path_query(value[:path]),
                message: value[:message].to_s.gsub(/\?\S*/, "?[OMITTED]"))
  end

  # Everything after the first "?", whatever it holds: a refused path may carry
  # spaces or newlines.
  def self.strip_path_query(path)
    path.to_s.sub(/\?.*/m, "?[OMITTED]")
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
      return Result.fail("Invalid path. Give a plain path starting with / (letters, digits, . _ ~ - /, optional ?query).")
    end

    body = input.key?("body") ? encode_body(input["body"]) : nil
    return Result.fail("body must be a JSON object, array, string, number or boolean.") if body == :invalid
    return Result.fail("body is over #{MAX_BODY} bytes.") if body && body.bytesize > MAX_BODY
    return Result.fail("A GET takes no body.") if body && http_method == "GET"

    timeout = input["timeout"].to_i
    timeout = DEFAULT_TIMEOUT unless timeout.positive?
    timeout = [ timeout, MAX_TIMEOUT ].min

    ssh = SshConnection.new(app.server)
    res = ssh.execute_with_status(curl_command(app, http_method, path, body, timeout))
    ssh_error = ssh.error.to_s
    parsed = parse(res[:stdout].to_s)
    request = request_state(res, parsed, http_method, ssh_error)
    status = parsed[:status]

    Result.ok({
      app:       app.name,
      method:    http_method,
      path:      path,
      ok:        res[:success] && status.to_i.between?(200, 299) && !parsed[:encode_failed],
      status:    status,
      request:   request,
      exit_code: res[:exit_code],
      body:      parsed[:body],
      body_encoding: parsed[:encoding],
      truncated: parsed[:bytes].to_i > parsed[:returned].to_i || parsed[:oversize] || parsed[:encode_failed],
      bytes:     parsed[:bytes],
      error:     (res[:stderr].to_s.strip.presence || ssh_error.presence unless res[:success]),
      message:   message(app, http_method, path, res, parsed, request, ssh_error),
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
  # - The response lands in a temp file. ulimit -f caps what curl can write
  #   (curl is killed past it, flagged as oversize); --max-filesize refuses a
  #   too-large declared size up front.
  # - Only the first MAX_OUTPUT bytes come back, base64-encoded so SSH chunking
  #   cannot split a multibyte character, then the status and full size.
  def curl_command(app, http_method, path, body, timeout)
    url = "http://127.0.0.1:#{app.published_port.to_i}#{path}"
    curl = [
      "curl -q -sS --noproxy '*' -m #{timeout.to_i} --max-filesize #{MAX_DOWNLOAD}",
      "-o \"$o\" -w '%{http_code}' -X #{http_method}"
    ]
    curl << "-H 'Content-Type: application/json' --data-binary @\"$b\"" if body
    curl << "'#{url}'"

    lines = [
      "command -v base64 >/dev/null 2>&1 || { echo 'base64 is not installed; nothing was sent' >&2; exit #{NO_BASE64}; }",
      "b=$(mktemp) && o=$(mktemp) || exit #{NO_TEMP}",
      "trap 'rm -f \"$b\" \"$o\"' EXIT"
    ]
    if body
      lines << "printf %s '#{Base64.strict_encode64(body)}' | base64 -d > \"$b\" || " \
               "{ echo 'could not decode the request body; nothing was sent' >&2; exit #{DECODE_FAILED}; }"
    end
    lines += [
      "code=$(ulimit -f #{MAX_DOWNLOAD / 1024}; #{curl.join(' ')})",
      "rc=$?",
      # A failed encode is reported in the marker (enc=1), separately from curl.
      "enc=$(head -c #{MAX_OUTPUT} \"$o\" | base64) && encrc=0 || encrc=1",
      "printf '%s' \"$enc\" | tr -d '\\n'",
      "printf '\\n#{STATUS_MARKER}%s %s %s %s' \"${code:-000}\" \"$(wc -c < \"$o\" | tr -d ' ')\" \"$rc\" \"$encrc\"",
      "exit $rc"
    ]
    lines.join("\n")
  end

  def parse(raw)
    idx = raw.rindex(STATUS_MARKER)
    return { body: nil, status: nil, bytes: nil, returned: 0, encoding: nil, oversize: false, encode_failed: false } unless idx

    status, bytes, rc, encrc = raw[(idx + STATUS_MARKER.length)..].to_s.split
    decoded = Base64.decode64(raw[0...idx].strip)
    text = decoded.dup.force_encoding(Encoding::UTF_8)
    body, encoding = text.valid_encoding? ? [ text, "utf-8" ] : [ Base64.strict_encode64(decoded), "base64" ]
    status = status.to_i.positive? ? status.to_i : nil
    # Killed by SIGXFSZ (128+25) or refused by --max-filesize (63): over the cap.
    oversize = [ 153, 63 ].include?(rc.to_i)

    { body: body, status: status, bytes: bytes&.to_i, returned: decoded.bytesize, encoding: encoding,
      oversize: oversize, encode_failed: encrc.to_i != 0 }
  end

  # "sent": the app answered. "not_sent": the request provably never left (SSH
  # down, script refused, nothing listening). "uncertain": curl may have sent
  # it and lost the answer — a POST may have taken effect; do not blindly retry.
  def request_state(res, parsed, http_method, ssh_error)
    return "sent" if parsed[:status]
    return "not_sent" if NOT_RUN.include?(res[:exit_code])
    return "not_sent" if CURL_NOT_SENT.include?(res[:exit_code]) && res[:stdout].to_s.include?(STATUS_MARKER)
    return "not_sent" if res[:stdout].to_s.empty? && ssh_error.to_s.match?(SSH_NOT_STARTED)

    http_method == "GET" && res[:success] ? "sent" : "uncertain"
  end

  def message(app, http_method, path, res, parsed, request, ssh_error)
    status = parsed[:status]
    if res[:exit_code] == DECODE_FAILED
      "The request body could not be decoded on #{app.server.name}; nothing was sent."
    elsif res[:exit_code] == NO_BASE64
      "#{app.server.name} has no base64 tool; nothing was sent."
    elsif request == "not_sent" && ssh_error.present? && !res[:stdout].to_s.include?(STATUS_MARKER)
      "Conductor could not open SSH to #{app.server.name} (#{ssh_error}); nothing was sent."
    elsif status && !res[:success]
      "#{http_method} #{path} on #{app.name} answered HTTP #{status}, but the response did not arrive whole (curl exit #{res[:exit_code]})."
    elsif status && parsed[:encode_failed]
      "#{http_method} #{path} on #{app.name} answered HTTP #{status}, but the response could not be encoded for transport."
    elsif request == "not_sent"
      "Could not reach #{app.name} on 127.0.0.1:#{app.published_port} (exit #{res[:exit_code]}) — nothing was sent. Is it deployed and up?"
    elsif request == "uncertain"
      "#{http_method} #{path} on #{app.name} got no answer (exit #{res[:exit_code]}); it may or may not have taken effect."
    else
      "#{http_method} #{path} on #{app.name} returned HTTP #{status || '?'}."
    end
  end
end
