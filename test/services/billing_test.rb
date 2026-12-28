require "test_helper"
require_relative "../support/fake_stripe"

class BillingTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include ActionMailer::TestHelper

  KEYS = { "STRIPE_SECRET_KEY" => "sk_test_x", "STRIPE_WEBHOOK_SECRET" => "whsec_x", "STRIPE_TAX" => nil }.freeze

  setup do
    @before = KEYS.keys.index_with { |key| ENV[key] }
    ENV.update(KEYS)
    @owner = User.create!(email: "owner@example.com")
    @org = Organization.create!(name: "Acme", signup_source: "customer")
    @org.add_member(@owner, role: :owner)
    @stripe = FakeStripe.new.set_up!
    @client = StripeClient.new(http: @stripe)
    @key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
  end

  teardown { ENV.update(@before) }

  def standing(org = @org) = Billing.standing(org.reload)
  def checkout = BillingCheckout.new(@org.reload, client: @client)
  def sync(id) = BillingSync.new(client: @client).call(@org.reload, id)
  def add_server(number) = @org.servers.create(name: "s#{number}", status: "online", ip_address: "93.184.216.#{number}", ssh_key: @key)

  def subscribe!(plan = "starter", interval = "month")
    checkout.subscribe(Plan.find(plan), interval, email: "owner@example.com", success_url: "https://x.example/ok", cancel_url: "https://x.example/no")
    @stripe.pay(@org.reload.stripe_checkout_session_id).tap { |subscription| sync(subscription["id"]) }
  end

  def travel_past_trial
    @org.update!(trial_ends_at: 1.day.ago)
  end

  test "nobody is billed without both keys, and never the operator's own" do
    travel_past_trial
    assert standing.locked?
    assert standing(Organization.create!(name: "Ours")).exempt?
    ENV["STRIPE_WEBHOOK_SECRET"] = nil
    assert standing.exempt?
    assert_nil TenantLimits.app_refusal(@org)
  end

  test "the trial starts once, when somebody is in" do
    empty = Organization.create!(name: "Nobody yet", signup_source: "customer")
    Billing.start_trial!(empty)
    assert_nil empty.trial_ends_at
    assert standing(empty).trial?, "billing switched on must not lock whoever has no date yet"

    Billing.start_trial!(@org)
    first = @org.trial_ends_at
    assert_in_delta 14.days.from_now, first, 5
    travel(3.days) { Billing.start_trial!(@org) }
    assert_equal first, @org.reload.trial_ends_at

    unchecked = Organization.create!(name: "No card", signup_source: "open_signup", trust_level: "new")
    unchecked.add_member(@owner, role: :owner)
    Billing.start_trial!(unchecked)
    assert_nil unchecked.trial_ends_at
  end

  test "a trial covers what the smallest plan covers" do
    assert add_server(1).persisted?
    assert add_server(2).persisted?
    assert_match(/The trial covers 2 servers/, add_server(3).errors.full_messages.to_sentence)

    @org.invitations.create!(email: "a@example.com", invited_by: @owner)
    @org.invitations.create!(email: "b@example.com", invited_by: @owner)
    assert_match(/3 people, open invitations included/, @org.invitations.create(email: "c@example.com", invited_by: @owner).errors.full_messages.to_sentence)
  end

  test "subscribing gives the plan's limits, also to a new sign-up" do
    @org.update!(signup_source: "open_signup", trust_level: "new", card_verified_at: Time.current)
    subscribe!("growth")
    assert standing.active?
    assert_equal [ "growth", 3900, "month" ], @org.subscription.slice(:plan, :amount, :interval).values
    (1..10).each { |number| assert add_server(number).persisted? }
    assert_match(/The Growth plan covers 10 servers/, add_server(11).errors.full_messages.to_sentence)
  end

  test "checkout asks for the price the page shows, and refuses any other" do
    subscribe!("growth", "year")
    session = @stripe.requests("POST", "/v1/checkout/sessions").sole
    price = @stripe.prices.find { |row| row["id"] == session.dig("line_items", 0, "price") }
    assert_equal [ 39_000, "usd", "year" ], [ price["unit_amount"], price["currency"], price.dig("recurring", "interval") ]
    assert_nil session["automatic_tax"]

    other = Organization.create!(name: "Other", signup_source: "customer")
    @stripe.prices.each { |row| row["unit_amount"] += 1 }
    error = assert_raises(BillingCheckout::Refused) do
      BillingCheckout.new(other, client: @client).subscribe(Plan.find("starter"), "month", email: "x@example.com", success_url: "a", cancel_url: "b")
    end
    assert_match(/does not match this page/, error.message)
    assert_equal 1, @stripe.sessions.size
  end

  test "a second subscription is refused, whether Conductor or only Stripe knows of the first" do
    subscribe!
    assert_match(/already have a subscription/, assert_raises(BillingCheckout::Refused) { subscribe! }.message)

    @org.subscription.destroy!
    assert_raises(BillingCheckout::Refused) { subscribe! }
    assert_equal "active", @org.reload.subscription.status, "it learns about the one it did not know"
    assert_equal 1, @stripe.subscriptions.size
  end

  test "a checkout left open in another tab is closed before a new one opens" do
    2.times { checkout.subscribe(Plan.find("starter"), "month", email: "o@example.com", success_url: "a", cancel_url: "b") }
    assert_equal %w[expired open], @stripe.sessions.values.pluck("status")

    # Paid a moment ago, and Stripe's list does not show it yet.
    subscription = @stripe.pay(@org.reload.stripe_checkout_session_id)
    @stripe.subscriptions.delete(subscription["id"])
    assert_match(/being processed/, assert_raises(BillingCheckout::Refused) { subscribe! }.message)
    assert_equal 2, @stripe.sessions.size
  end

  test "a checkout that is paid while the next one is being opened is not paid for twice" do
    checkout.subscribe(Plan.find("starter"), "month", email: "o@example.com", success_url: "a", cancel_url: "b")
    first = @org.reload.stripe_checkout_session_id
    @stripe.define_singleton_method(:call) do |verb, path, params, once = nil|
      # After any look at the session itself, and Stripe's list of subscriptions is behind.
      if [ verb, path ] == [ "GET", "/v1/checkout/sessions" ] && sessions[first]["status"] == "open"
        subscriptions.delete(pay(first)["id"])
      end
      super(verb, path, params, once)
    end
    assert_match(/being processed/, assert_raises(BillingCheckout::Refused) { subscribe! }.message)
    assert_equal 1, @stripe.sessions.size
  end

  test "a payment that an event told us of is not paid for again while Stripe's list is behind" do
    subscribe!
    def @stripe.call(verb, path, params, once = nil) = path == "/v1/subscriptions" ? [ 200, { data: [] }.to_json ] : super
    assert_match(/already have a subscription/, assert_raises(BillingCheckout::Refused) { subscribe! }.message)
    assert_equal 1, @stripe.sessions.size

    # Unless it has ended, and only our copy does not know.
    @stripe.subscriptions.values.sole.merge!("status" => "canceled", "ended_at" => Time.current.to_i)
    subscribe!("growth")
    assert_equal 2, @stripe.sessions.size
  end

  test "somebody with more servers than any plan covers is told whom to ask" do
    @org.stub(:servers, Struct.new(:count).new(31)) do
      paying = BillingCheckout.new(@org, client: @client)
      @org.stub(:reload, @org) do
        error = assert_raises(BillingCheckout::Refused) { paying.subscribe(Plan.all.last, "month", email: "o@example.com", success_url: "a", cancel_url: "b") }
        assert_match(/contact support/, error.message)
        assert_no_match(/larger plan/, error.message)
      end
    end
  end

  test "changing plan goes through Stripe's confirmation page, and not to one that is too small" do
    subscribe!("growth")
    checkout.change(Plan.find("business"), "month", return_url: "https://x.example")
    portal = @stripe.requests("POST", "/v1/billing_portal/sessions").last
    assert_equal "subscription_update_confirm", portal.dig("flow_data", "type")
    change = @stripe.configurations.find { |row| row.dig("metadata", "conductor") == "change" }
    assert_equal change["id"], portal["configuration"]
    assert_match(/the plan you have/, assert_raises(BillingCheckout::Refused) { checkout.change(Plan.find("growth"), "month", return_url: "x") }.message)

    3.times { |number| add_server(number + 1) }
    assert_match(/covers 2 servers and you have 3/, assert_raises(BillingCheckout::Refused) { checkout.change(Plan.find("starter"), "month", return_url: "x") }.message)
  end

  test "a failed payment: everything works for the grace days, then read-only, then paid again" do
    travel_past_trial
    found = subscribe!
    assert add_server(1).persisted?

    found["status"] = "past_due"
    assert_enqueued_emails(1) { 2.times { sync(found["id"]) } }
    assert standing.grace?
    assert add_server(2).persisted?
    assert_match(/Update the card first/, assert_raises(BillingCheckout::Refused) { checkout.change(Plan.find("growth"), "month", return_url: "x") }.message)

    travel 15.days
    sync(found["id"])
    assert standing.locked?
    assert_match(/no active plan/, add_server(3).errors.full_messages.to_sentence)
    assert_match(/no active plan/, @org.apps.create(name: "New", slug: "new", server: @org.servers.first, repository_url: "https://github.com/x/y.git").errors.full_messages.to_sentence)

    found["status"] = "active"
    sync(found["id"])
    assert standing.active?
    assert_nil @org.subscription.past_due_since
  end

  test "when Stripe gives up early, the days promised still count" do
    travel_past_trial
    found = subscribe!
    found["status"] = "past_due"
    sync(found["id"])
    travel 5.days
    found.merge!("status" => "canceled", "ended_at" => Time.current.to_i)
    sync(found["id"])
    assert standing.grace?
    travel 10.days
    assert standing.locked?
  end

  test "cancelling keeps the plan until the end of what was paid" do
    travel_past_trial
    found = subscribe!
    found["cancel_at_period_end"] = true
    sync(found["id"])
    assert standing.active?
    assert_in_delta 30.days.from_now, @org.subscription.cancel_at, 60

    found.merge!("status" => "canceled", "ended_at" => Time.current.to_i)
    sync(found["id"])
    assert standing.locked?
    subscribe!("growth")
    assert_equal [ true, "growth" ], [ standing.active?, @org.subscription.plan ]
    sync(found["id"]) # a late event about the old one
    assert standing.active?
  end

  test "a paid subscription is taken up when the one we know has ended, whatever we heard of it" do
    travel_past_trial
    first = subscribe!
    first.merge!("status" => "canceled", "ended_at" => Time.current.to_i) # and no event about it arrived
    second = @stripe.subscribe(@org.stripe_customer_id, @stripe.prices.first)
    assert_equal "active", sync(second["id"])
    assert_equal second["id"], @org.reload.subscription.stripe_id
  end

  test "of two live ones the second is reported, and used as soon as the first has ended" do
    travel_past_trial
    first = subscribe!
    second = @stripe.subscribe(@org.stripe_customer_id, @stripe.prices.first)
    assert_match(/second live subscription/, sync(second["id"]))
    first.merge!("status" => "canceled", "ended_at" => Time.current.to_i)
    sync(first["id"])
    assert standing.active?
    assert_equal second["id"], @org.subscription.stripe_id
  end

  test "a paid one is used in place of one whose payment failed" do
    travel_past_trial
    first = subscribe!
    first["status"] = "unpaid"
    sync(first["id"])
    @org.subscription.update!(past_due_since: 20.days.ago)
    assert standing.locked?
    second = @stripe.subscribe(@org.stripe_customer_id, @stripe.prices.first)
    FakeStripe.during(@stripe) { BillingSweepJob.perform_now }
    assert_equal [ true, second["id"] ], [ standing.active?, @org.subscription.stripe_id ]
    sync(first["id"])
    assert_equal [ true, second["id"] ], [ standing.active?, @org.subscription.stripe_id ], "the old one's events change nothing"
  end

  test "going back to one that was never paid brings no new days of grace" do
    travel_past_trial
    first = subscribe!
    first["status"] = "past_due"
    first["items"]["data"][0]["current_period_start"] = 40.days.ago.to_i
    sync(first["id"])
    @org.subscription.update!(past_due_since: 40.days.ago)
    second = @stripe.subscribe(@org.stripe_customer_id, @stripe.prices.first)
    sync(first["id"])
    assert_equal [ true, second["id"] ], [ standing.active?, @org.subscription.stripe_id ]

    second.merge!("status" => "canceled", "ended_at" => Time.current.to_i)
    sync(second["id"])
    assert_equal first["id"], @org.reload.subscription.stripe_id
    assert standing.locked?
    refute standing.backups_stopped?, "its backups go on for the days promised"
    travel(Plan.backup_days_after + 1.minute) { assert standing.backups_stopped? }

    # One that failed only just now has its days.
    first["items"]["data"][0]["current_period_start"] = 1.hour.ago.to_i
    @org.subscription.update!(stripe_id: second["id"])
    sync(first["id"])
    assert standing.grace?
  end

  test "an organization that Stripe charges does not become the operator's own" do
    found = subscribe!
    assert_match(/Cancel/, assert_raises(Organization::SourceChangeRefused) { @org.reload.treat_as_team!(by: @owner) }.message)
    assert @org.reload.customer?
    found.merge!("status" => "canceled", "ended_at" => Time.current.to_i)
    sync(found["id"])
    @org.reload.treat_as_team!(by: @owner)
    refute @org.reload.customer?
  end

  test "two card checks at once end with one customer" do
    calls = 0
    http = lambda do |_verb, path, _params|
      if path == "/v1/customers"
        calls += 1
        # The other request was faster, and wrote its own down.
        Organization.where(id: @org.id).update_all(stripe_customer_id: "cus_first")
        [ 200, { id: "cus_second" }.to_json ]
      else
        [ 200, { id: "seti_1", client_secret: "s" }.to_json ]
      end
    end
    StripeCardCheck.new(http: http).start!(@org, email: "o@example.com")
    assert_equal [ 1, "cus_first" ], [ calls, @org.reload.stripe_customer_id ]
  end

  test "a checkout paid long ago, for a subscription that is over, stands in nobody's way" do
    first = subscribe!
    first.merge!("status" => "canceled", "ended_at" => Time.current.to_i)
    second = @stripe.subscribe(@org.stripe_customer_id, @stripe.prices.first) # made by hand, in Stripe
    sync(second["id"])
    second.merge!("status" => "canceled", "ended_at" => Time.current.to_i)
    sync(second["id"])
    subscribe!("growth")
    assert_equal [ true, "growth" ], [ standing.active?, @org.subscription.plan ]
  end

  test "the daily sweep finds a subscription nobody told us about" do
    travel_past_trial
    @org.update!(stripe_customer_id: "cus_mine")
    @stripe.subscribe("cus_mine", @stripe.prices.first)
    FakeStripe.during(@stripe) { BillingSweepJob.perform_now }
    assert standing.active?

    @org.subscription.update!(status: "canceled", stripe_id: "sub_gone")
    @stripe.subscriptions["sub_gone"] = @stripe.subscriptions["sub_1"].merge("id" => "sub_gone", "status" => "canceled")
    FakeStripe.during(@stripe) { BillingSweepJob.perform_now }
    assert_equal [ true, "sub_1" ], [ standing.active?, @org.subscription.stripe_id ]
  end

  # Somebody else's hands: a session of their own, as every process has.
  def while_locked
    session = PG.connect(Organization.connection.raw_connection.conninfo_hash.compact)
    session.exec("SELECT pg_advisory_lock(#{EdgeLock::BILLING_NAMESPACE}, #{@org.id})")
    yield
  ensure
    session&.close
  end

  test "Stripe is asked, and a checkout is opened, by one at a time" do
    found = subscribe!
    wait = Billing::LOCK_WAIT
    silence_warnings { Billing.const_set(:LOCK_WAIT, 0) }
    while_locked do
      @stripe.calls.clear
      assert_raises(EdgeLock::Busy) { sync(found["id"]) }
      assert_match(/Another change/, assert_raises(BillingCheckout::Refused) { subscribe! }.message)
      assert_empty @stripe.calls, "an answer from before the lock could be older than what is written"
    end
  ensure
    silence_warnings { Billing.const_set(:LOCK_WAIT, wait) }
  end

  test "a checkout whose answer was lost is closed too" do
    checkout.subscribe(Plan.find("starter"), "month", email: "o@example.com", success_url: "a", cancel_url: "b")
    @org.reload.update!(stripe_checkout_session_id: nil)
    checkout.subscribe(Plan.find("growth"), "month", email: "o@example.com", success_url: "a", cancel_url: "b")
    assert_equal %w[expired open], @stripe.sessions.values.pluck("status")
  end

  test "a plan must cover the people too, and a locked organization invites nobody" do
    3.times { |number| @org.add_member(User.create!(email: "p#{number}@example.com")) }
    assert_match(/Starter covers 3 people and you have 4/, assert_raises(BillingCheckout::Refused) { subscribe! }.message)
    subscribe!("growth")
    assert_match(/you have 4/, assert_raises(BillingCheckout::Refused) { checkout.change(Plan.find("starter"), "month", return_url: "x") }.message)

    @org.subscription.destroy!
    travel_past_trial
    assert_match(/no active plan/, @org.reload.invitations.create(email: "c@example.com", invited_by: @owner).errors.full_messages.to_sentence)
  end

  test "two at once do not both get the last place" do
    add_server(1)
    counted = []
    seen = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| counted << payload[:sql] }
    add_server(2)
    ActiveSupport::Notifications.unsubscribe(seen)
    lock = counted.index { |sql| sql.include?("FOR NO KEY UPDATE") }
    count = counted.index { |sql| sql.match?(/COUNT\(\*\) FROM "servers"/) }
    assert lock && count && lock < count, "the count comes after the lock, in the same transaction"
  end

  test "somebody who joins during the count is counted twice, never not at all" do
    counted = []
    seen = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| counted << payload[:sql][/COUNT\(\*\) FROM "(invitations|memberships)"/, 1] }
    TenantLimits.people(@org)
    ActiveSupport::Notifications.unsubscribe(seen)
    assert_equal %w[invitations memberships], counted.compact
  end

  test "a payment the bank has not confirmed is no subscription" do
    @org.update!(stripe_customer_id: "cus_mine")
    found = @stripe.subscribe("cus_mine", @stripe.prices.first, status: "incomplete")
    sync(found["id"])
    assert standing.trial?
  end

  test "a subscription of another customer is never taken over" do
    found = @stripe.subscribe("cus_other", @stripe.prices.first)
    @org.update!(stripe_customer_id: "cus_mine")
    assert_equal "belongs to another customer", sync(found["id"])
    assert_nil @org.reload.subscription
  end

  test "a locked organization cannot deploy, and its scheduled backups stop only after thirty days" do
    app = @org.apps.create!(name: "Shop", slug: "shop", server: add_server(1), deploy_method: "docker", repository_url: "https://github.com/x/y.git")
    app.server.update!(ownership_verified_at: Time.current)
    ours = Backup.new(provider: "aws_s3", bucket_name: "acme-backups", schedule: "daily", enabled: true).tap { |backup| backup.save!(validate: false) }
    theirs = Backup.new(organization: @org, app: app, server: app.server, provider: "aws_s3", bucket_name: "acme-backups", enabled: true).tap { |backup| backup.save!(validate: false) }
    travel_past_trial

    assert_match(/no active plan/, TenantLimits.deploy_refusal(app.reload))
    assert_equal [ ours, theirs ].sort_by(&:id), Billing.with_backups(Backup.where(id: [ ours, theirs ])).sort_by(&:id)
    travel 30.days
    assert_equal [ ours ], Billing.with_backups(Backup.where(id: [ ours, theirs ])).to_a

    @org.update!(complimentary_plan: "growth")
    assert_nil TenantLimits.deploy_refusal(app.reload)
    assert_equal 2, Billing.with_backups(Backup.where(id: [ ours, theirs ])).count
    @org.update!(complimentary_until: Date.yesterday)
    assert standing.locked?
  end

  test "each email goes out once, to the owners" do
    @org.add_member(User.create!(email: "member@example.com"), role: :member)
    @org.update!(trial_ends_at: 14.days.from_now)
    sent = []
    46.times do |day|
      travel_to(day.days.from_now + 1.minute) { perform_enqueued_jobs { BillingSweepJob.perform_now } }
      travel_back
      sent.concat(ActionMailer::Base.deliveries.map { |mail| [ day, mail.subject, mail.to ] })
      ActionMailer::Base.deliveries.clear
    end
    assert_equal [ 11, 14, 37, 44 ], sent.pluck(0)
    assert_equal [ [ "owner@example.com" ] ], sent.pluck(2).uniq
    assert_equal [ /trial ends/, /paused/, /stop on/, /have stopped/ ].zip(sent.pluck(1)).map { |pattern, subject| pattern.match?(subject) }.uniq, [ true ]
  end

  test "the client reaches nothing but its list, and says when Stripe is away" do
    [ [ :post, "/v1/charges" ], [ :post, "/v1/prices" ], [ :get, "/v1/subscriptions/sub_1/../../charges" ], [ :post, "/v1/subscriptions/sub_1" ] ].each do |verb, path|
      assert_match(/refused/, assert_raises(StripeClient::Error) { @client.public_send(verb, path) }.message)
    end
    @stripe.down = true
    assert_match(/could not be reached/, assert_raises(StripeClient::Error) { @client.get("/v1/prices") }.message)
    assert_equal "a%5Bb%5D%5B0%5D%5Bc%5D=1&d=true", StripeClient.encode(a: { b: [ { c: 1 } ] }, d: true, e: nil)
  end

  test "setting up twice makes everything once" do
    assert_equal [ 3, 6, 2 ], [ @stripe.products.size, @stripe.prices.size, @stripe.configurations.size ]
    @stripe.set_up!
    assert_equal [ 3, 6, 2 ], [ @stripe.products.size, @stripe.prices.size, @stripe.configurations.size ]
    manage = @stripe.configurations.find { |row| row.dig("metadata", "conductor") == "manage" }
    refute manage["features"].key?("subscription_update"), "a plan changes only through Conductor, which checks that it fits"
  end

  test "plans come from the file" do
    assert_equal [ "$15", "$390", "$1,234.50" ], [ Plan.find("starter").price("month"), Plan.find("growth").price("year"), Plan.format(123_450) ]
    assert Plan.find("business").covers_people?(1000)
  end
end
