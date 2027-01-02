# Hides an app's stored secrets in text. It knows exact values only: one that Conductor
# does not store, or that a command prints in another form (base64, reversed), stays
# visible. It is there against accidents, not against the owner who runs the command.
#
# Works on bytes. Output is cut at a number of bytes, and a cut inside a character would
# otherwise make the piece of the secret before it unrecognizable.
class AppSecretMask
  HIDDEN = "[HIDDEN]".freeze
  # Shorter values ("1", "yes") are part of ordinary text everywhere.
  SHORTEST = 4
  # A line of a longer secret, such as a private key, that is worth hiding on its own.
  SHORTEST_LINE = 16
  SECRET_NAME = /pass|secret|token|key|credential|private|database_url|dsn|auth|signature|salt/i
  # The setting is the secret itself, whatever it holds: DB_PASSWORD, but not AUTH_ENABLED
  # or AUTH_BYPASS, and not a switch such as REQUIRE_TOKEN.
  CREDENTIAL_NAME = /(password|passwd|passphrase|(\A|_)(pass|secret|token|key|credentials?|signature|salt))\z/i
  SWITCH_NAME = /(\A|_)(allow|check|disable|enable|enforce|has|is|require|send|skip|use|validate|verify|with)_/i
  # What a setting such as AUTH_ENABLED holds. Hidden, it would be gone from every text.
  EVERYDAY = /\A(true|false|none|null)\z/i
  # TOKEN_TTL, PASSWORD_MIN_LENGTH: a number there is a measure, not a password.
  MEASURE_NAME = /_(ttl|timeout|expiry|expiration|expires_in|length|size|count|limit|port|days|hours|minutes|seconds)\z/i
  USER_IN_URL = %r{://[^/?#\s:@]*:}n
  PASSWORD_PARAMETER = /(?:\A|[?&;\s])(?:password|passwd|pwd)=([^&;\s]+)/in

  def self.for(app)
    settings = app.env_variables.to_a + app.migration_env_variables.to_a
    secret, plain = settings.partition { |setting| setting.secret? || secret_by_name?(setting.key, setting.value.to_s) }
    values = secret.map(&:value) + app.derived_database_urls.values + app.databases.map(&:password) +
             app.inherited_registry_pairs.map(&:last) + [ app.webhook_secret, app.deploy_key&.private_key ]

    new(values + passwords_in(values + plain.map(&:value)))
  end

  def self.secret_by_name?(name, value)
    return true if name.match?(CREDENTIAL_NAME) && !name.match?(SWITCH_NAME)

    name.match?(SECRET_NAME) && !value.match?(EVERYDAY) && !(name.match?(MEASURE_NAME) && value.match?(/\A\d+\z/))
  end
  private_class_method :secret_by_name?

  def self.passwords_in(values)
    passwords = values.compact.flat_map { |value| value.b.lines(chomp: true) }.flat_map { |line| line.scan(PASSWORD_PARAMETER).flatten + passwords_in_addresses(line) }
    # Programs disagree on whether "+" means a space.
    passwords + passwords.flat_map { |password| %i[decode_www_form_component decode_uri_component].map { |how| URI.public_send(how, password) rescue password } }
  end

  # The password in scheme://user:password@host. One that was not encoded as it should be
  # can have any sign in it, "@" too, so it may end at each "@" that follows, up to where
  # the address has its parameters (?name=).
  def self.passwords_in_addresses(line)
    _, user, rest = line.partition(USER_IN_URL)
    return [] if user.empty?

    parameters = rest.index(/\?[\w.-]+=/n, rest.index("@") || 0) || rest.bytesize
    ends = rest.byteslice(0, parameters).enum_for(:scan, "@").map { Regexp.last_match.begin(0) }
    ends.first(8).map { |at| rest.byteslice(0, at) } + passwords_in_addresses(rest)
  end
  private_class_method :passwords_in_addresses

  def initialize(secrets)
    @secrets = secrets.compact.flat_map { |secret| forms_of(secret.to_s.b) }.map(&:b)
                      .reject { |secret| secret.bytesize < SHORTEST }.uniq
  end

  # A command's parts, as many as there were. They are shown next to each other, so a
  # secret with a space in it that was typed as several of them is hidden in each.
  def mask_parts(parts)
    hidden = hidden_places(parts.map(&:b).join(" ".b))
    start = 0
    parts.map do |part|
      from, to = start, start + part.bytesize
      start = to + 1
      within = hidden.filter_map { |first, last| [ [ first, from ].max - from, [ last, to ].min - from ] if first < to && last > from }
      hide(part.b, within)
    end
  end

  # `cut:` says that the text was cut off, so that its end may be the start of a secret.
  def mask(text, cut: false)
    bytes = text.to_s.b
    hide(bytes, hidden_places(bytes, cut: cut))
  end

  private

  def hidden_places(bytes, cut: false)
    found = @secrets.flat_map { |secret| places(bytes, secret) }
    found << split_by_cut(bytes) if cut
    merged(found.compact)
  end

  def hide(bytes, places)
    places.reverse_each { |from, to| bytes[from...to] = HIDDEN.b }
    bytes.force_encoding(Encoding::UTF_8).scrub("?")
  end

  # As it was saved and without the space around it, since a line break at the end is often
  # saved and seldom printed; with either kind of line break; as JSON prints it; and each
  # longer line of it.
  def forms_of(secret)
    saved = [ secret, secret.strip ]
    whole = saved.flat_map { |form| [ form, form.gsub(/\r?\n/n, "\n".b), form.gsub(/\r?\n/n, "\r\n".b) ] }.uniq
    lines = saved.flat_map { |form| form.lines(chomp: true) }.select { |line| line.bytesize >= SHORTEST_LINE }

    [ *whole, *whole.flat_map { |form| json_forms(form) }, *lines ]
  end

  def json_forms(form)
    text = form.dup.force_encoding(Encoding::UTF_8)
    text.valid_encoding? ? [ JSON.generate(text), text.to_json ].map { |json| json[1..-2] } : []
  end

  def places(bytes, secret)
    found, from = [], 0
    while (at = bytes.index(secret, from))
      found << [ at, at + secret.bytesize ]
      from = at + 1
    end
    found
  end

  def split_by_cut(bytes)
    longest = @secrets.filter_map { |secret| start_at_the_end(bytes, secret) }.max
    [ bytes.bytesize - longest, bytes.bytesize ] if longest
  end

  # How much of the secret's start the text ends with. Looks for its first bytes instead of
  # trying every length: there may be many secrets of thousands of bytes.
  def start_at_the_end(bytes, secret)
    head, from = secret.byteslice(0, SHORTEST), [ bytes.bytesize - secret.bytesize + 1, 0 ].max
    while (at = bytes.index(head, from))
      return bytes.bytesize - at if secret.start_with?(bytes.byteslice(at..))
      from = at + 1
    end
    (SHORTEST - 1).downto(1).find { |size| bytes.end_with?(secret.byteslice(0, size)) }
  end

  # Secrets may overlap in the text. Replacing them one by one would leave the rest of one visible.
  def merged(places)
    places.sort.each_with_object([]) do |(from, to), all|
      if all.any? && from <= all.last[1]
        all.last[1] = [ all.last[1], to ].max
      else
        all << [ from, to ]
      end
    end
  end
end
