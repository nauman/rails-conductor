require "test_helper"

class CloudflareDnsRecordTest < ActiveSupport::TestCase
  # A CloudflareClient stub recording the calls it received.
  class FakeClient
    attr_reader :seen, :deleted
    attr_reader :deleted_ids
    def initialize(record: { "id" => "rec1" }, records: nil)
      @record = record
      @records = records
      @deleted_ids = []
    end
    attr_reader :seen_kwargs
    def upsert_dns_record(zone, name:, content:, type:, proxied:, priority: nil)
      @seen = [ zone, name, content, type, proxied ]
      @seen_kwargs = { zone: zone, name: name, content: content, type: type,
                       proxied: proxied, priority: priority }
      CloudflareClient::Result.new(ok: true, data: { "id" => "rec1", "name" => name })
    end
    def dns_record(_zone, _name, type: nil) = CloudflareClient::Result.new(ok: true, data: @record)
    def dns_records(_zone, _name, type: nil) = CloudflareClient::Result.new(ok: true, data: Array(@records || [ @record ].compact))
    def delete_dns_record(zone, id)
      @deleted = [ zone, id ]
      @deleted_ids << id
      CloudflareClient::Result.new(ok: true, data: {})
    end
  end

  setup do
    user = User.create!(email: "dns@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @cred = @org.credentials.create!(name: "intellecta", provider: "cloudflare", api_key: "tok",
                                     zones: [ { "id" => "z1", "name" => "platepose.com", "account_id" => "a" } ].to_json,
                                     account_id: "a", verified_at: Time.current)
  end

  def cf_creds = Credential.where(provider: "cloudflare")

  # The same Cloudflare account connected a second time, as after replacing a token.
  def connect_again(verified_at:)
    @org.credentials.create!(name: "newer", provider: "cloudflare", api_key: "tok2",
                             zones: @cred.zones, account_id: "a", verified_at: verified_at)
  end

  def connection_used(creds = cf_creds)
    used = nil
    CloudflareDnsRecord.new(creds, client_for: ->(c) { used = c; FakeClient.new })
                       .set!(domain: "old.platepose.com", content: "203.0.113.10")
    used
  end

  test "a connection that still passes the daily check is used before one that stopped" do
    @cred.update_columns(verified_at: 29.days.ago)
    newer = connect_again(verified_at: 1.day.ago)
    assert_equal newer, connection_used
    assert_equal newer, connection_used([ @cred, newer ])
  end

  test "between two healthy connections the choice does not depend on which was checked last" do
    @cred.update_columns(verified_at: 2.hours.ago)
    newer = connect_again(verified_at: 1.hour.ago)
    assert_equal @cred, connection_used([ newer, @cred ])
  end

  test "with no healthy connection the most recently checked one is still tried" do
    @cred.update_columns(verified_at: 29.days.ago)
    newer = connect_again(verified_at: 5.days.ago)
    assert_equal newer, connection_used
  end

  test "upserts an A record in the owning (parent) zone" do
    fake = FakeClient.new
    res = CloudflareDnsRecord.new(cf_creds, client_for: ->(_c) { fake }).set!(domain: "old.platepose.com", content: "146.190.222.165")
    assert res.ok?, res.message
    assert_equal [ "z1", "old.platepose.com", "146.190.222.165", "A", false ], fake.seen
    assert_match(/A old.platepose.com → 146.190.222.165 set in Cloudflare \(intellecta\)/, res.message)
  end

  test "passes type + proxied through" do
    fake = FakeClient.new
    CloudflareDnsRecord.new(cf_creds, client_for: ->(_c) { fake }).set!(domain: "www.platepose.com", content: "platepose.com", type: "cname", proxied: true)
    assert_equal [ "z1", "www.platepose.com", "platepose.com", "CNAME", true ], fake.seen
  end

  test "fails clearly when no connected account owns the domain" do
    res = CloudflareDnsRecord.new(cf_creds, client_for: ->(_c) { FakeClient.new }).set!(domain: "unrelated.com", content: "1.1.1.1")
    refute res.ok?
    assert_match(/No connected Cloudflare account owns/, res.message)
  end

  test "requires domain and content" do
    refute CloudflareDnsRecord.new(cf_creds).set!(domain: "", content: "1.1.1.1").ok?
    refute CloudflareDnsRecord.new(cf_creds).set!(domain: "x.platepose.com", content: "").ok?
  end

  test "delete! removes the record in the owning zone" do
    fake = FakeClient.new(record: { "id" => "rec9" })
    res = CloudflareDnsRecord.new(cf_creds, client_for: ->(_c) { fake }).delete!(domain: "old.platepose.com")
    assert res.ok?, res.message
    assert_equal [ "z1", "rec9" ], fake.deleted
    assert_match(/Deleted old.platepose.com/, res.message)
  end

  test "delete! is idempotent when the record is already absent" do
    fake = FakeClient.new(record: nil)
    res = CloudflareDnsRecord.new(cf_creds, client_for: ->(_c) { fake }).delete!(domain: "gone.platepose.com")
    assert res.ok?
    assert_nil fake.deleted
    assert_match(/already absent/, res.message)
  end

  test "delete! fails when no connected account owns the domain" do
    res = CloudflareDnsRecord.new(cf_creds, client_for: ->(_c) { FakeClient.new }).delete!(domain: "unrelated.com")
    refute res.ok?
    assert_match(/No connected Cloudflare account owns/, res.message)
  end

  # TXT support exists so domain verification and email records — SPF, DKIM,
  # SES/Google identity tokens — stop requiring the Cloudflare dashboard.
  test "writes a TXT record" do
    client = FakeClient.new
    r = CloudflareDnsRecord.new(cf_creds, client_for: ->(_) { client })
                           .set!(domain: "google._domainkey.platepose.com",
                                 content: "v=DKIM1; k=rsa; p=MIIBIjANBg", type: "TXT")

    assert r.ok?, r.message
    _zone, name, content, type, proxied = client.seen
    assert_equal "google._domainkey.platepose.com", name
    assert_equal "TXT", type
    assert_equal "v=DKIM1; k=rsa; p=MIIBIjANBg", content
    assert_equal false, proxied
  end

  # Cloudflare rejects a proxied TXT; refusing here explains why instead of
  # forwarding a request that cannot succeed.
  test "refuses to proxy a TXT record" do
    r = CloudflareDnsRecord.new(cf_creds, client_for: ->(_) { FakeClient.new })
                           .set!(domain: "platepose.com", content: "v=spf1 -all",
                                 type: "TXT", proxied: true)

    assert_not r.ok?
    assert_match(/cannot be proxied/, r.message)
  end

  # MX is supported now — see the MX section below. SRV still is not.
  test "refuses an unsupported record type" do
    r = CloudflareDnsRecord.new(cf_creds, client_for: ->(_) { FakeClient.new })
                           .set!(domain: "_sip._tcp.platepose.com", content: "sip.example.com", type: "SRV")

    assert_not r.ok?
    assert_match(/Unsupported record type SRV/, r.message)
  end

  # A name can carry several records. Deleting only the first while reporting
  # success leaves it still resolving — a false success on a destructive action,
  # which is worse than failing, because the caller believes it is done.
  test "deletes EVERY record at the name, not just the first" do
    client = FakeClient.new(records: [ { "id" => "a1", "type" => "A" },
                                       { "id" => "a2", "type" => "A" },
                                       { "id" => "q1", "type" => "AAAA" } ])

    r = CloudflareDnsRecord.new(cf_creds, client_for: ->(_) { client }).delete!(domain: "platepose.com")

    assert r.ok?, r.message
    assert_equal %w[a1 a2 q1], client.deleted_ids, "every record must go"
    assert_match(/3 record\(s\)/, r.message)
    assert_match(/2×A/, r.message)
  end

  test "reports already-absent without claiming a deletion" do
    client = FakeClient.new(records: [])

    r = CloudflareDnsRecord.new(cf_creds, client_for: ->(_) { client }).delete!(domain: "platepose.com")

    assert r.ok?
    assert_empty client.deleted_ids
    assert_match(/already absent/, r.message)
  end

  # --- MX ------------------------------------------------------------------
  #
  # Without MX, email-deliverability setup could not be done through Conductor
  # at all: SES/Postmark custom MAIL-FROM needs an MX at the bounce subdomain,
  # so it had to be clicked into the Cloudflare dashboard by hand.

  test "writes an MX record with its priority" do
    fake = FakeClient.new
    res = CloudflareDnsRecord.new(cf_creds, client_for: ->(_c) { fake })
            .set!(domain: "bounce.platepose.com", type: "MX",
                  content: "feedback-smtp.ap-southeast-2.amazonses.com", priority: 10)

    assert res.ok?, res.message
    assert_equal "MX", fake.seen_kwargs[:type]
    assert_equal 10, fake.seen_kwargs[:priority]
    assert_match(/MX bounce.platepose.com → feedback-smtp/, res.message)
    assert_match(/priority 10/, res.message)
  end

  # Cloudflare rejects an MX with no priority, so refuse locally with a reason
  # rather than forwarding a request that cannot succeed.
  test "an MX without a priority is refused, not sent" do
    fake = FakeClient.new
    res = CloudflareDnsRecord.new(cf_creds, client_for: ->(_c) { fake })
            .set!(domain: "bounce.platepose.com", type: "MX", content: "mail.example.com")

    assert_not res.ok?
    assert_match(/priority/i, res.message)
    assert_nil fake.seen, "nothing should reach Cloudflare"
  end

  test "an MX priority outside 0-65535 is refused" do
    fake = FakeClient.new
    [ -1, 65_536 ].each do |bad|
      res = CloudflareDnsRecord.new(cf_creds, client_for: ->(_c) { fake })
              .set!(domain: "bounce.platepose.com", type: "MX", content: "m.example.com", priority: bad)
      assert_not res.ok?, "priority #{bad} must be refused"
    end
    assert_nil fake.seen
  end

  test "MX cannot be proxied" do
    fake = FakeClient.new
    res = CloudflareDnsRecord.new(cf_creds, client_for: ->(_c) { fake })
            .set!(domain: "bounce.platepose.com", type: "MX", content: "m.example.com",
                  priority: 10, proxied: true)

    assert_not res.ok?
    assert_match(/cannot be proxied/i, res.message)
  end

  # A priority on a non-MX record is meaningless; silently dropping it would be
  # worse than saying so, because the caller believes it was applied.
  test "a priority on a non-MX record is refused" do
    fake = FakeClient.new
    res = CloudflareDnsRecord.new(cf_creds, client_for: ->(_c) { fake })
            .set!(domain: "a.platepose.com", type: "A", content: "1.2.3.4", priority: 10)

    assert_not res.ok?
    assert_match(/only.*MX/i, res.message)
  end

  test "non-MX records still send no priority" do
    fake = FakeClient.new
    CloudflareDnsRecord.new(cf_creds, client_for: ->(_c) { fake })
      .set!(domain: "a.platepose.com", type: "A", content: "1.2.3.4")

    assert_nil fake.seen_kwargs[:priority]
  end
end
