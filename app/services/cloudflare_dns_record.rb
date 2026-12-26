# Create or update a Cloudflare DNS record (A/CNAME) for a domain in an account
# Conductor is connected to. Idempotent (upsert). Resolves the owning zone from
# the given Cloudflare credentials, then delegates to CloudflareClient. Zero
# vault — Conductor already holds the account token.
class CloudflareDnsRecord
  include CloudflareZoneResolver

  Result = Struct.new(:ok, :message, :record, keyword_init: true) do
    def ok? = ok
  end

  # credentials: a collection of Cloudflare Credential records the actor can use.
  def initialize(credentials, client_for: nil)
    @credentials = credentials
    @client_for = client_for || ->(cred) { CloudflareClient.new(cred.api_key) }
  end

  # Record types Conductor will write. TXT matters for domain verification and
  # email — DKIM, SPF, SES/Google identity tokens — which previously had to be
  # done by hand in the Cloudflare dashboard.
  # MX matters for email deliverability: SES/Postmark custom MAIL-FROM needs an
  # MX at the bounce subdomain, and without it that setup had to be clicked into
  # the Cloudflare dashboard by hand — outside Conductor's audit trail entirely.
  SUPPORTED_TYPES = %w[A AAAA CNAME TXT MX].freeze

  # Cloudflare requires a priority on MX and rejects one anywhere else.
  PRIORITY_TYPE = "MX".freeze
  PRIORITY_RANGE = (0..65_535)

  # Only address-shaped records can sit behind Cloudflare's proxy. Asking to
  # proxy a TXT record is an API error, so refuse it here with a reason rather
  # than forwarding a request that cannot succeed.
  PROXYABLE_TYPES = %w[A AAAA CNAME].freeze

  def set!(domain:, content:, type: "A", proxied: false, priority: nil)
    return failure("A domain (record name) is required.") if domain.blank?
    return failure("A content value is required (an IP for A, a hostname for CNAME, the value for TXT/MX).") if content.blank?

    type = type.to_s.upcase
    unless SUPPORTED_TYPES.include?(type)
      return failure("Unsupported record type #{type}. Supported: #{SUPPORTED_TYPES.join(', ')}.")
    end

    if (err = validate_priority(type, priority))
      return failure(err)
    end

    if proxied && !PROXYABLE_TYPES.include?(type)
      return failure("#{type} records cannot be proxied through Cloudflare — set proxied: false.")
    end
    r, cred = with_a_token_that_may(domain) do |client, zone|
      client.upsert_dns_record(zone["id"], name: domain, content: content, type: type, proxied: proxied,
                                           priority: (priority&.to_i if type == PRIORITY_TYPE))
    end
    return failure("No connected Cloudflare account owns #{domain}. Connect + Verify the account first.") unless r
    return failure("Setting the DNS record failed: #{r.error}") unless r.ok?

    detail = type == PRIORITY_TYPE ? "priority #{priority.to_i}" : "proxied: #{proxied}"
    Result.new(ok: true, record: r.data,
               message: "#{type} #{domain} → #{content} set in Cloudflare (#{cred.name}); #{detail}.")
  end

  # Delete the record for `domain` from the owning zone. Idempotent — reports OK
  # when there's already no record to delete.
  def delete!(domain:)
    return failure("A domain (record name) is required.") if domain.blank?

    step = nil
    found = []
    r, cred = with_a_token_that_may(domain) do |client, zone|
      # ALL records at this name. Deleting only the first and reporting success
      # would leave the name resolving — the worst kind of result for a
      # destructive action, because the caller believes it is done.
      step = "Couldn't read the DNS records for #{domain}"
      result = client.dns_records(zone["id"], domain)
      next result unless result.ok?

      Array(result.data).each do |rec|
        step = "Deleting the #{rec['type']} record for #{domain} failed"
        result = client.delete_dns_record(zone["id"], rec["id"])
        break unless result.ok?

        found << rec
      end
      result
    end
    return failure("No connected Cloudflare account owns #{domain}. Connect + Verify the account first.") unless r
    return failure("#{step}: #{r.error}") unless r.ok?

    if found.empty?
      return Result.new(ok: true, record: nil,
                        message: "#{domain} has no DNS record in Cloudflare (already absent).")
    end

    types = found.map { |r| r["type"] }.tally.map { |t, n| n > 1 ? "#{n}×#{t}" : t }.join(", ")
    Result.new(ok: true, record: found.first,
               message: "Deleted #{domain} from Cloudflare (#{cred.name}) — #{found.size} record(s): #{types}.")
  end

  private

  # Cloudflare says the same for a token that is dead and one that may not edit DNS.
  REFUSED_TOKEN = /authentication|authoriz|invalid (api|access) token|permission/i

  # The same account may be connected more than once. A refused token has changed
  # nothing, so the next one is tried; any other error is about the record, and stays.
  # Returns [result, credential], or nil when no account owns the domain.
  def with_a_token_that_may(domain)
    refused = []
    owners = cloudflare_zones_for(@credentials, domain)
    closest = owners.map { |_, zone| zone["name"].length }.max
    owners = owners.select { |_, zone| zone["name"].length == closest }
    # A domain that moved between accounts leaves a dead zone of the same name behind,
    # where every change succeeds and nothing happens. Nothing here says which is which.
    if owners.map { |_, zone| zone["id"] }.uniq.many?
      return [ CloudflareClient::Result.new(ok: false, error: "#{owners.map { |cred, _| cred.name }.to_sentence} each have a zone of their own for it, " \
                                                              "and only one is live. Deactivate or re-verify the connection that is out of date"), nil ]
    end

    owners.each do |cred, zone|
      result = yield @client_for.call(cred), zone
      return [ result, cred ] if result.ok? || !result.error.to_s.match?(REFUSED_TOKEN)

      refused << "#{cred.name} (#{result.error})"
    end
    return nil if refused.empty?

    [ CloudflareClient::Result.new(ok: false, error: "Cloudflare refused the token of #{refused.to_sentence}. " \
                                                     "Verify that connection again, with a token that can edit DNS"), nil ]
  end

  # Refuse locally rather than forwarding a request Cloudflare will reject — and
  # never silently DROP a priority the caller supplied, because they would
  # believe it was applied.
  def validate_priority(type, priority)
    if type == PRIORITY_TYPE
      return "An MX record needs a priority (e.g. 10)." if priority.blank?
      unless priority.to_s.match?(/\A\d+\z/) && PRIORITY_RANGE.cover?(priority.to_i)
        return "MX priority must be a whole number between #{PRIORITY_RANGE.first} and #{PRIORITY_RANGE.last}."
      end
    elsif priority.present?
      return "A priority applies only to MX records, not #{type}."
    end
    nil
  end

  def failure(message) = Result.new(ok: false, message: message)
end
