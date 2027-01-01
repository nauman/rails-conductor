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
  SECRET_NAME = /pass|secret|token|key|credential|private|database_url|dsn/i
  # The password in scheme://user:password@host. The second is for one that was not encoded
  # as it should be, so that it may have any sign in it: it takes all up to the last @.
  PASSWORD_IN_URL = [ %r{\w+://[^/?#\s:@]*:([^/?#\s]+)@}, %r{\w+://[^/?#\s:@]*:(\S+)@} ].freeze

  def self.for(app)
    settings = app.env_variables.to_a + app.migration_env_variables.to_a
    secret, plain = settings.partition { |setting| setting.secret? || setting.key.match?(SECRET_NAME) }
    values = secret.map(&:value) + app.derived_database_urls.values + app.databases.map(&:password) + app.inherited_registry_pairs.map(&:last)

    new(values + passwords_in(values + plain.map(&:value)))
  end

  def self.passwords_in(values)
    passwords = values.compact.flat_map { |value| PASSWORD_IN_URL.flat_map { |pattern| value.scan(pattern).flatten } }
    # Programs disagree on whether "+" means a space.
    passwords + passwords.flat_map { |password| %i[decode_www_form_component decode_uri_component].map { |how| URI.public_send(how, password) rescue password } }
  end

  def initialize(secrets)
    @secrets = secrets.compact.flat_map { |secret| forms_of(secret.to_s) }.map(&:b)
                      .reject { |secret| secret.bytesize < SHORTEST }.uniq
  end

  # `cut:` says that the text was cut off, so that its end may be the start of a secret.
  def mask(text, cut: false)
    bytes = text.to_s.b
    found = @secrets.flat_map { |secret| places(bytes, secret) }
    found << split_by_cut(bytes) if cut

    merged(found.compact).reverse_each { |from, to| bytes[from...to] = HIDDEN.b }
    bytes.force_encoding(Encoding::UTF_8).scrub("?")
  end

  private

  def forms_of(secret)
    # Often saved with a line break at its end, and printed without.
    bare = secret.strip
    lines = bare.lines(chomp: true)
    return [ secret, bare ] if lines.size < 2

    # As it is, with either kind of line break, as JSON prints it, and each line of it.
    whole = [ secret, bare, lines.join("\n"), lines.join("\r\n") ]
    [ *whole, *whole.map { |form| form.to_json[1..-2] }, *lines.select { |line| line.length >= SHORTEST_LINE } ]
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
    longest = @secrets.filter_map { |secret|
      (secret.bytesize - 1).downto(1).find { |size| bytes.end_with?(secret.byteslice(0, size)) }
    }.max
    [ bytes.bytesize - longest, bytes.bytesize ] if longest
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
