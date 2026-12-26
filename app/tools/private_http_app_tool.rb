# Call a PRIVATE app's HTTP endpoint from its own server, over Conductor's SSH
# identity: curl to 127.0.0.1:<published port>. This is how a client with
# Conductor access (an agent on another machine) reaches a service that has no
# domain and binds loopback only (App#host_port_flags) — no SSH key, no public
# port, no tunnel.
#
# Deliberately narrow: docker apps with NO domain only (a public app is reached
# through its domain), GET or POST only, a plain path, a JSON body. Nothing the
# caller sends reaches the shell or the process list: the URL and body go in a
# curl config file uploaded with mode 0600 and deleted when the call ends.
# Bodies and query values never reach the audit log (McpCall reads
# .audit_arguments / .audit_result) or the Rails log (filter_parameter_logging).
class PrivateHttpAppTool
  include ActorScoped

  METHODS = %w[GET POST].freeze
  # Path and optional query: unreserved URL characters plus / ? = & % only.
  PATH_RE = %r{\A/[A-Za-z0-9._~/-]*(\?[A-Za-z0-9._~=&%-]*)?\z}
  # A header's name, and the ones curl or the app's own framing decide.
  HEADER_RE = /\A[A-Za-z0-9-]{1,64}\z/
  FIXED_HEADERS = %w[host content-type content-length transfer-encoding connection expect].freeze
  MAX_HEADERS = 10
  MAX_BODY = 64 * 1024
  MAX_OUTPUT = 64 * 1024
  # Most bytes curl may write to the server's temp file, enforced by ulimit
  # whatever the curl version. ulimit -f counts 1024-byte blocks in bash and
  # 512 in dash, so the limit is set in KiB: at most this, at least half of it.
  # Only MAX_OUTPUT bytes come back.
  MAX_DOWNLOAD = 10 * 1024 * 1024
  # The whole call fits inside the shortest timeout on Conductor's own request
  # path: Thruster's HTTP_WRITE_TIMEOUT (30s by default; kamal-proxy allows
  # 120s). It also keeps one of Conductor's six request slots from being held
  # long. Upload + preflight + run slack + curl: 4 + 3 + 4 + 15 = 26s.
  DEFAULT_TIMEOUT = 12
  MAX_TIMEOUT = 15
  UPLOAD_DEADLINE = 4
  RUN_SLACK = 4
  CLEANUP_DEADLINE = 3
  # Script exits before curl runs: no temp files, body not decodable.
  NO_TEMP = 91
  NO_TOOLS = 92
  NO_REQUEST_FILE = 93
  NOT_THIS_APP = 94
  INSPECT_FAILED = 95
  NOT_RUN = [ NO_TEMP, NO_TOOLS, NO_REQUEST_FILE, NOT_THIS_APP, INSPECT_FAILED ].freeze
  # Everything the script runs besides curl; checked before the request goes out.
  TOOLS = %w[curl base64 head tr wc mktemp grep timeout docker].freeze
  # Seconds the whole docker preflight may take, however many containers match.
  PREFLIGHT_TIMEOUT = 3
  # SshConnection errors that can only happen before a session exists. A
  # timeout is NOT here: it can fire after curl has sent the request.
  SSH_NOT_STARTED = /\A(Authentication failed|Connection refused|Could not resolve hostname|No SSH key|No IP address)/
  # curl exit codes that mean no request reached the app.
  CURL_NOT_SENT = [ 6, 7 ].freeze # could not resolve / could not connect
  # The response frame: BODY_MARKER, base64, newline, STATUS_MARKER and fields.
  # Anything before BODY_MARKER (a login banner, say) is ignored.
  BODY_MARKER = "__CONDUCTOR_HTTP_BODY__"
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
    # A malformed app_id (an array, say) would become an IN query and pick one.
    if input.key?("app_id") && !input["app_id"].to_s.match?(/\A\d+\z/)
      return Result.fail("app_id must be a single app id.")
    end
    if input.key?("app_name") && !input["app_name"].is_a?(String)
      return Result.fail("app_name must be a single name.")
    end
    # App names are unique only within an organization: a request must never go
    # to whichever same-named app the lookup happens to return.
    if input["app_id"].blank? && input["app_name"].present? &&
       visible_apps.where(name: input["app_name"]).limit(2).count > 1
      return Result.fail("More than one app is named #{input['app_name']}; pass app_id.")
    end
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
    return Result.fail("body must be a JSON object, array, string, finite number or boolean.") if body == :invalid
    return Result.fail("body is over #{MAX_BODY} bytes.") if body && body.bytesize > MAX_BODY
    return Result.fail("A GET takes no body.") if body && http_method == "GET"

    headers, header_error = headers_from_env(app, input["headers_from_env"])
    return Result.fail(header_error) if header_error

    timeout = input["timeout"].to_i
    timeout = DEFAULT_TIMEOUT unless timeout.positive?
    timeout = [ timeout, MAX_TIMEOUT ].min

    ssh = SshConnection.new(app.server)
    request_file = "/tmp/conductor-http-#{SecureRandom.hex(16)}.curlrc"
    # If the upload outlives its deadline, the worker deletes the file itself once
    # the upload ends: nothing will run it, and it holds the caller's data.
    uploaded = within(UPLOAD_DEADLINE, on_late: -> { ssh.execute("rm -f '#{request_file}'") }) do
      ssh.upload_content(curl_config(app, path, body, headers), request_file, mode: 0o600)
    end
    uploaded = false if uploaded == :deadline
    unless uploaded
      upload_error = ssh.error.presence || "upload took over #{UPLOAD_DEADLINE}s" # read before cleanup resets it
      remove_request_file(ssh, request_file) # a partial upload may have left it
      return Result.ok(not_sent(app, http_method, path, upload_error.to_s))
    end
    res = within(timeout + PREFLIGHT_TIMEOUT + RUN_SLACK) do
      ssh.execute_with_status(curl_command(app, http_method, request_file, timeout))
    end
    res = { success: false, exit_code: nil, stdout: "", stderr: "", deadline: true } if res == :deadline
    res = { success: false, exit_code: nil, stdout: "", stderr: "" } unless res.is_a?(Hash)
    ssh_error = res[:deadline] ? "no reply within the call's deadline" : ssh.error.to_s
    # The script deletes the file itself once it starts; if it never printed a
    # result it may not have started, so delete it from here too.
    remove_request_file(ssh, request_file) unless res[:stdout].to_s.include?(STATUS_MARKER) || NOT_RUN.include?(res[:exit_code])
    parsed = parse(res[:stdout].to_s)
    request = request_state(res, parsed, http_method, ssh_error)
    status = parsed[:status]

    Result.ok({
      app:       app.name,
      method:    http_method,
      path:      path,
      ok:        res[:success] && parsed[:curl_rc].to_i.zero? && status.to_i.between?(200, 299) && !parsed[:encode_failed],
      status:    status,
      request:   request,
      exit_code: res[:exit_code],
      body:      without(headers.values, parsed[:body], encoding: parsed[:encoding]),
      body_encoding: parsed[:encoding],
      # An answer cut off mid-download (curl failed after a status) is partial too.
      truncated: (parsed[:bytes].to_i > parsed[:returned].to_i) || parsed[:oversize] || parsed[:encode_failed] ||
                 (parsed[:status].present? && (!res[:success] || parsed[:curl_rc].to_i != 0)),
      bytes:     parsed[:bytes],
      error:     error_text(res, ssh_error),
      message:   message(app, http_method, path, res, parsed, request, ssh_error),
      _organization: app.organization || app.server&.organization
    })
  end

  private

  # Every body is sent as JSON: a string becomes a JSON string, so "hello" and
  # "true" arrive as the strings they are.
  def encode_body(body)
    return :invalid unless finite?(body)

    case body
    when Hash, Array, String, Numeric, true, false then body.to_json
    else :invalid
    end
  end

  # JSON has no Infinity or NaN; to_json would quietly send null in their place.
  def finite?(value)
    case value
    when Float then value.finite?
    when Hash then value.values.all? { |v| finite?(v) }
    when Array then value.all? { |v| finite?(v) }
    else true
    end
  end

  # {"X-Api-Key" => "API_KEY"}: the caller names a variable of THIS app and Conductor
  # fills it in. The value goes into the uploaded request file, like the body.
  # Returns [headers, nil] or [nil, why not].
  def headers_from_env(app, wanted)
    return [ {}, nil ] if wanted.nil?
    unless wanted.is_a?(Hash) && wanted.size <= MAX_HEADERS && wanted.values.all?(String)
      return [ nil, "headers_from_env must be an object of up to #{MAX_HEADERS} header names, each with the name of an environment variable." ]
    end

    wanted.each_with_object([ {}, nil ]) do |(name, key), (headers, _)|
      return [ nil, "#{name.inspect} is not a header private_http can set." ] if !name.match?(HEADER_RE) || FIXED_HEADERS.include?(name.downcase)

      # Only what the running app is given: not a migration's credentials.
      value = app.env_variables.find_by(key: key)&.value
      return [ nil, "#{app.name} has no environment variable #{key}." ] if value.blank?
      return [ nil, "#{key} cannot be sent as a header: it must be one line of plain characters." ] unless value.match?(/\A[\x20-\x7e]+\z/)

      headers[name] = value
    end
  end

  # An app that echoes its request back would put the value in the answer.
  # As sent, and as JSON writes it.
  def without(secrets, body, encoding: nil)
    return body if secrets.empty? || body.nil?
    return Base64.strict_encode64(without(secrets, Base64.decode64(body))) if encoding == "base64"

    secrets.flat_map { |secret| [ secret, secret.to_json[1..-2] ] }.uniq.reduce(body) { |text, form| text.gsub(form, "[REDACTED]") }
  end

  # The request itself, as a curl config file (curl -K): the URL with its query
  # and the JSON body, quoted with curl's config escapes (\\ and \"). JSON from
  # to_json has no raw newlines, and never starts with "@", so curl reads it as
  # literal data, not a file name.
  def curl_config(app, path, body, headers = {})
    lines = [ "url = #{config_quote("http://127.0.0.1:#{app.published_port.to_i}#{path}")}" ]
    if body
      lines << "header = \"Content-Type: application/json\""
      lines << "data-binary = #{config_quote(body)}"
    end
    headers.each { |name, value| lines << "header = #{config_quote("#{name}: #{value}")}" }
    lines.join("\n") + "\n"
  end

  def config_quote(str)
    %("#{str.gsub('\\') { '\\\\' }.gsub('"') { '\\"' }}")
  end

  # A POSIX sh script, run by the SSH user's shell. It holds only constants,
  # integers, the app's container name and the random request-file path —
  # nothing the caller sent.
  #
  # - Before anything is sent: every tool it needs exists, and a running
  #   container labelled with the app's stable resource key (service=app-<id>,
  #   set by AppDeployer and DockerRollback) publishes 127.0.0.1:<port>. Not the
  #   container name: it follows the mutable slug, so a renamed or deleted app's
  #   container could otherwise answer for another.
  # - curl sends the path as given (--path-as-is): /a/../b is not rewritten to /b.
  # - curl ignores ~/.curlrc (-q, which must come first) and every proxy setting
  #   (--noproxy '*'): the request goes to loopback and nowhere else. The
  #   request file is deleted on exit, whatever happens.
  # - The response lands in a temp file. ulimit -f caps what curl can write
  #   (curl is killed past it, flagged as oversize); --max-filesize refuses a
  #   too-large declared size up front.
  # - Only the first MAX_OUTPUT bytes come back, base64-encoded so SSH chunking
  #   cannot split a multibyte character, then status, full size, curl's exit
  #   and whether reading or encoding the response failed.
  def curl_command(app, http_method, request_file, timeout)
    curl = "curl -q -K \"$c\" -sS --path-as-is --noproxy '*' -m #{timeout.to_i} --max-filesize #{MAX_DOWNLOAD} " \
           "-o \"$o\" -w '%{http_code}' -X #{http_method}"
    [
      "c='#{request_file}'",
      "trap 'rm -f \"$c\" \"$o\" \"$h\"' EXIT",
      "[ -f \"$c\" ] || { echo 'the request file is missing; nothing was sent' >&2; exit #{NO_REQUEST_FILE}; }",
      "for t in #{TOOLS.join(' ')}; do command -v \"$t\" >/dev/null 2>&1 || { echo \"$t is not installed; nothing was sent\" >&2; exit #{NO_TOOLS}; }; done",
      "own=$(timeout #{PREFLIGHT_TIMEOUT} sh -c '#{preflight(app)}')",
      "case \"$own\" in",
      "  yes) ;;",
      "  none) echo 'no running container of #{app.resource_key} (infra revision #{app.infra_revision.to_i}) publishes 127.0.0.1:#{app.published_port.to_i}; nothing was sent' >&2; exit #{NOT_THIS_APP} ;;",
      "  *) echo 'docker could not be inspected in time; nothing was sent' >&2; exit #{INSPECT_FAILED} ;;",
      "esac",
      "o=$(mktemp) && h=$(mktemp) || exit #{NO_TEMP}",
      "code=$(ulimit -f #{MAX_DOWNLOAD / 1024}; #{curl})",
      "rc=$?",
      # Read, then encode: each step's failure is reported (enc=1), apart from curl's.
      "head -c #{MAX_OUTPUT} \"$o\" > \"$h\" && enc=$(base64 < \"$h\") && encrc=0 || encrc=1",
      "printf '%s' '#{BODY_MARKER}'",
      "printf '%s' \"$enc\" | tr -d '\\n'",
      "printf '\\n#{STATUS_MARKER}%s %s %s %s' \"${code:-000}\" \"$(wc -c < \"$o\" | tr -d ' ')\" \"$rc\" \"$encrc\"",
      "exit $rc"
    ].join("\n")
  end

  def strict_decode(text)
    Base64.strict_decode64(text)
  rescue ArgumentError
    nil
  end

  def remove_request_file(ssh, request_file)
    within(CLEANUP_DEADLINE) { ssh.execute("rm -f '#{request_file}'") }
  end

  # Run the block in its own thread and stop WAITING after `seconds`, returning
  # :deadline. Timeout.timeout is not enough: net-ssh's ensure block can still
  # block on closing a stalled session after it fires.
  #
  # An abandoned worker is not left to live forever: it runs under its own
  # Timeout of `seconds + WORKER_GRACE`, and if it finishes late it runs
  # `on_late` (cleanup for work the caller has given up on).
  WORKER_GRACE = 10

  def within(seconds, on_late: nil)
    late = false
    done = false
    lock = Mutex.new
    worker = Thread.new do
      Thread.current.report_on_exception = false
      begin
        Timeout.timeout(seconds + WORKER_GRACE) { yield }
      ensure
        # However the work ended (done, raised, timed out): if the caller had
        # already given up on it, clean up, under its own bound. Reading `late`
        # and setting `done` together closes the race with the caller.
        gave_up = lock.synchronize { done = true; late }
        if on_late && gave_up
          begin
            Timeout.timeout(CLEANUP_DEADLINE) { on_late.call }
          rescue StandardError, Timeout::Error
            nil
          end
        end
      end
    end
    return worker.value if worker.join(seconds)

    finished = lock.synchronize { late = true unless done; done }
    # It finished between the join and the flag: a result in time after all.
    finished ? worker.value : :deadline
  rescue StandardError
    nil
  end

  # Does a running container labelled service=<resource key>, built for the
  # app's CURRENT infra revision (an older one may still run, wired to the old
  # database or shape), publish
  # 127.0.0.1:<port> over TCP? Prints yes, none, or failed (docker could not be
  # asked); nothing at all if the timeout cut it off. Run under one timeout by the
  # caller, inside single quotes, so it holds no single quote.
  def preflight(app)
    port = app.published_port.to_i
    key = app.resource_key.to_s
    raise ArgumentError, "unexpected resource key #{key}" unless key.match?(/\A[a-z0-9-]+\z/)

    "ids=$(docker ps -q -f label=service=#{key} -f label=conductor.infra_revision=#{app.infra_revision.to_i}) " \
      "|| { echo failed; exit 0; }; " \
      "for cid in $ids; do " \
      "m=$(docker port \"$cid\") || { echo failed; exit 0; }; " \
      "printf \"%s\\n\" \"$m\" | grep -q \"^[0-9]*/tcp -> 127[.]0[.]0[.]1:#{port}\\$\" && { echo yes; exit 0; }; " \
      "done; echo none"
  end

  # stderr, or the SSH failure when nothing came back. Never stdout: on a failed
  # command SshConnection#error can hold the encoded response.
  def error_text(res, ssh_error)
    return nil if res[:success]

    res[:stderr].to_s.strip.presence || (ssh_error.presence if res[:stdout].to_s.empty?)
  end

  def not_sent(app, http_method, path, error)
    {
      app: app.name, method: http_method, path: path, ok: false, status: nil, request: "not_sent",
      exit_code: nil, body: nil, body_encoding: nil, truncated: false, bytes: nil, error: error,
      message: "Conductor could not upload the request to #{app.server.name} (#{error}); nothing was sent.",
      _organization: app.organization || app.server&.organization
    }
  end

  def parse(raw)
    idx = raw.rindex(STATUS_MARKER)
    return { body: nil, status: nil, bytes: nil, returned: 0, encoding: nil, oversize: false, encode_failed: false } unless idx

    fields = raw[(idx + STATUS_MARKER.length)..].to_s.split
    # An incomplete marker means the script could not finish reporting.
    fields = [ fields[0], fields[1], fields[2], "1" ] unless fields.size == 4 && fields.all? { |f| f.match?(/\A\d+\z/) }
    status, bytes, rc, encrc = fields
    start = raw.rindex(BODY_MARKER, idx)
    decoded = start ? strict_decode(raw[(start + BODY_MARKER.length)...idx].strip) : nil
    # The frame must hold exactly what the server says it read.
    encrc = "1" if decoded.nil? || decoded.bytesize != [ bytes.to_i, MAX_OUTPUT ].min
    decoded ||= "".b
    text = decoded.dup.force_encoding(Encoding::UTF_8)
    body, encoding = text.valid_encoding? ? [ text, "utf-8" ] : [ Base64.strict_encode64(decoded), "base64" ]
    status = status.to_i.positive? ? status.to_i : nil
    # Killed by SIGXFSZ (128+25) or refused by --max-filesize (63): over the cap.
    oversize = [ 153, 63 ].include?(rc.to_i)

    { body: body, status: status, bytes: bytes&.to_i, returned: decoded.bytesize, encoding: encoding,
      oversize: oversize, encode_failed: encrc.to_i != 0, curl_rc: rc.to_i }
  end

  # "sent": the app answered. "not_sent": the request provably never left (SSH
  # down, script refused, nothing listening). "uncertain": curl may have sent
  # it and lost the answer — a POST may have taken effect; do not blindly retry.
  def request_state(res, parsed, _http_method, ssh_error)
    return "not_sent" if NOT_RUN.include?(res[:exit_code])

    if res[:stdout].to_s.include?(STATUS_MARKER)
      # The frame is the evidence: curl's own exit code, not the SSH one.
      return "sent" if parsed[:status]
      return "not_sent" if CURL_NOT_SENT.include?(parsed[:curl_rc])

      return "uncertain"
    end
    return "not_sent" if res[:stdout].to_s.empty? && ssh_error.to_s.match?(SSH_NOT_STARTED)

    "uncertain"
  end

  def message(app, http_method, path, res, parsed, request, ssh_error)
    status = parsed[:status]
    if res[:exit_code] == NO_REQUEST_FILE
      "The uploaded request was missing on #{app.server.name}; nothing was sent."
    elsif res[:exit_code] == NO_TOOLS
      "#{app.server.name} lacks a tool the call needs (#{res[:stderr].to_s.strip}); nothing was sent."
    elsif res[:exit_code] == NO_TEMP
      "#{app.server.name} could not create temp files (disk full or /tmp not writable?); nothing was sent."
    elsif res[:exit_code] == INSPECT_FAILED
      "Docker on #{app.server.name} could not be inspected in time; nothing was sent. Try again."
    elsif res[:exit_code] == NOT_THIS_APP
      "#{app.name}'s container is not running with 127.0.0.1:#{app.published_port} published; nothing was sent. Deploy it, or fix the app's port."
    elsif request == "not_sent" && ssh_error.present? && !res[:stdout].to_s.include?(STATUS_MARKER)
      "Conductor could not open SSH to #{app.server.name} (#{ssh_error}); nothing was sent."
    elsif status && (!res[:success] || parsed[:curl_rc].to_i != 0)
      "#{http_method} #{path} on #{app.name} answered HTTP #{status}, but the response did not arrive whole (curl exit #{parsed[:curl_rc].to_i.zero? ? res[:exit_code] : parsed[:curl_rc]})."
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
