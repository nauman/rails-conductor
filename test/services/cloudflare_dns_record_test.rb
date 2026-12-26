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

  # One Cloudflare account can be connected twice; the older token is the likelier dead one.
  class RefusingClient < FakeClient
    def initialize(error) = (super(); @error = error)
    def upsert_dns_record(*, **) = refuse
    def dns_records(*, **) = refuse
    def refuse = CloudflareClient::Result.new(ok: false, error: @error)
  end

  def second_account(verified_at:)
    @org.credentials.create!(name: "newer", provider: "cloudflare", api_key: "tok2", zones: @cred.zones, account_id: "a", verified_at: verified_at)
  end

  def record_with(clients)
    CloudflareDnsRecord.new(cf_creds, client_for: ->(c) { clients.fetch(c.name) })
  end

  test "the most recently verified account is asked first" do
    second_account(verified_at: 1.minute.from_now)
    newer = FakeClient.new
    assert_match(/\(newer\)/, record_with("newer" => newer, "intellecta" => RefusingClient.new("x")).set!(domain: "a.platepose.com", content: "1.1.1.1").message)
  end

  test "a refused token gives way to the next account that owns the domain" do
    second_account(verified_at: 1.day.ago)
    works = FakeClient.new
    dns = record_with("intellecta" => RefusingClient.new("Authentication error"), "newer" => works)
    assert dns.set!(domain: "a.platepose.com", content: "1.1.1.1").ok?
    assert dns.delete!(domain: "a.platepose.com").ok?
    assert_equal [ "rec1" ], works.deleted_ids
  end

  test "when every token is refused, the message names the connections" do
    second_account(verified_at: 1.day.ago)
    refusing = RefusingClient.new("Authentication error")
    res = record_with("intellecta" => refusing, "newer" => refusing).set!(domain: "a.platepose.com", content: "1.1.1.1")
    refute res.ok?
    assert_match(/refused the token of intellecta \(Authentication error\) and newer.*can edit DNS/, res.message)
  end

  # A domain that moved between accounts leaves a dead zone of the same name behind.
  test "another account's zone of the same name is not a stand-in" do
    second_account(verified_at: 1.day.ago).update!(zones: [ { "id" => "old", "name" => "platepose.com" } ].to_json)
    [ RefusingClient.new("Authentication error"), FakeClient.new ].each do |live|
      dns = record_with("intellecta" => live, "newer" => FakeClient.new(records: []))
      refute dns.delete!(domain: "a.platepose.com").ok?
      assert_match(/intellecta and newer each have a zone/, dns.set!(domain: "a.platepose.com", content: "1.1.1.1").message)
    end
  end

  test "an error about the record is not retried with another account" do
    second_account(verified_at: 1.day.ago)
    works = FakeClient.new
    res = record_with("intellecta" => RefusingClient.new("Content for A record is invalid."), "newer" => works).set!(domain: "a.platepose.com", content: "x")
    refute res.ok?
    assert_nil works.seen
  end

  test "the closest zone wins over its parent" do
    @cred.update!(zones: [ { "id" => "z1", "name" => "platepose.com" }, { "id" => "z2", "name" => "eu.platepose.com" } ].to_json)
    fake = FakeClient.new
    record_with("intellecta" => fake).set!(domain: "a.eu.platepose.com", content: "1.1.1.1")
    assert_equal "z2", fake.seen.first
  end
end
