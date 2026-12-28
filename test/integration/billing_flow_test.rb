require "test_helper"
require_relative "../support/fake_stripe"

class BillingFlowTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @before = BillingTestKeys.to_h { |key, _| [ key, ENV[key] ] }
    ENV.update(BillingTestKeys)
    @owner = User.create!(email: "owner@example.com")
    @org = Organization.create!(name: "Acme", signup_source: "customer", onboarded_at: Time.current)
    @org.add_member(@owner, role: :owner)
    @stripe = FakeStripe.new.set_up!
    sign_in(@owner)
  end
  BillingTestKeys = { "STRIPE_SECRET_KEY" => "sk_test_x", "STRIPE_WEBHOOK_SECRET" => "whsec_x" }.freeze

  teardown { ENV.update(@before) }

  def sign_in(user)
    reset!
    session_record = Passwordless::Session.create!(authenticatable: user)
    get "/users/sign_in/#{session_record.to_param}/#{session_record.token}"
  end

  def signed(body, time: Time.current.to_i, secret: "whsec_x") = "t=#{time},v1=#{OpenSSL::HMAC.hexdigest('SHA256', secret, "#{time}.#{body}")},v0=x"

  def stripe_says(kind, object, id: "evt_#{SecureRandom.hex(4)}", livemode: false, signature: nil)
    body = { id: id, type: kind, livemode: livemode, data: { object: object } }.to_json
    post stripe_webhook_path, params: body, headers: { "Content-Type" => "application/json", "Stripe-Signature" => signature || signed(body) }
  end

  test "an invitation the plan does not cover is an answer, not an error page" do
    @org.update!(trial_ends_at: 1.day.ago)
    assert_no_difference("Invitation.count") { post invitations_path, params: { invitation: { email: "x@example.com", role: "member" } } }
    assert_redirected_to members_path
    follow_redirect!
    assert_match "no active plan", response.body
  end

  test "from choosing a plan to paying for it, and the webhook that says so" do
    FakeStripe.during(@stripe) do
      get billing_path
      assert_response :success
      assert_select "[data-plan]", 3

      post subscribe_billing_path(plan: "growth", interval: "month")
      assert_redirected_to "https://checkout.stripe.com/c/pay"
      found = @stripe.pay(@org.reload.stripe_checkout_session_id)

      perform_enqueued_jobs do
        stripe_says("customer.subscription.created", found, id: "evt_1")
        assert_response :ok
        stripe_says("customer.subscription.created", found, id: "evt_1")
      end
      assert_equal [ "growth", "active" ], @org.reload.subscription.slice(:plan, :status).values
      assert_equal [ [ "evt_1", "active" ] ], BillingEvent.pluck(:stripe_id, :outcome)

      get returned_billing_path(session_id: @org.stripe_checkout_session_id)
      assert_redirected_to billing_path
      follow_redirect!
      assert_match "is on the Growth plan", response.body

      post change_billing_path(plan: "business", interval: "month")
      assert_redirected_to "https://billing.stripe.com/p/session"
      post manage_billing_path
      assert_redirected_to "https://billing.stripe.com/p/session"
    end
  end

  test "coming back from Stripe is enough when the webhook is late" do
    FakeStripe.during(@stripe) do
      post subscribe_billing_path(plan: "starter", interval: "year")
      @stripe.pay(@org.reload.stripe_checkout_session_id)
      get returned_billing_path(session_id: "cs_test_someone_elses")
      assert_nil @org.reload.subscription
      get returned_billing_path(session_id: @org.stripe_checkout_session_id)
      assert_equal "active", @org.reload.subscription.status
    end
  end

  test "an invoice event finds its subscription, and an event that fails is tried again" do
    FakeStripe.during(@stripe) do
      @org.update!(stripe_customer_id: "cus_1")
      found = @stripe.subscribe("cus_1", @stripe.prices.first, status: "past_due")
      invoice = { object: "invoice", customer: "cus_1", parent: { subscription_details: { subscription: found["id"] } } }
      @stripe.down = true
      assert_enqueued_jobs(1, only: BillingEventJob) { stripe_says("invoice.payment_failed", invoice, id: "evt_9") }
      assert_nil BillingEvent.sole.processed_at
      assert_enqueued_jobs(1, only: BillingEventJob) { stripe_says("invoice.payment_failed", invoice, id: "evt_9") }
      @stripe.down = false
      BillingEventJob.perform_now(BillingEvent.sole.id)
      assert Billing.standing(@org.reload).grace?

      get dashboard_path
      assert_select "[data-billing-banner=grace]", 1
    end
  end

  test "only Stripe can say so" do
    object = { object: "subscription", id: "sub_1", customer: "cus_1" }
    body = { id: "evt_1", type: "customer.subscription.updated", livemode: false, data: { object: object } }.to_json
    [ "", "t=1", signed(body, secret: "whsec_other"), signed(body, time: 10.minutes.ago.to_i), signed(body, time: 10.minutes.from_now.to_i),
      signed("#{body} "), "t=#{Time.current.to_i},v1=" ].each do |signature|
      post stripe_webhook_path, params: body, headers: { "Content-Type" => "application/json", "Stripe-Signature" => signature }
      assert_response :bad_request, signature
    end
    stripe_says("customer.subscription.updated", object, livemode: true)
    stripe_says("charge.refunded", object)
    assert_response :ok
    assert_equal 0, BillingEvent.count

    ENV["STRIPE_WEBHOOK_SECRET"] = nil
    post stripe_webhook_path, params: body
    assert_response :not_found
  end

  test "a member can look and not spend" do
    member = User.create!(email: "member@example.com")
    @org.add_member(member, role: :editor)
    sign_in(member)
    FakeStripe.during(@stripe) do
      get billing_path
      assert_response :success
      assert_select "form[action*='/billing/']", 0
      [ subscribe_billing_path(plan: "starter", interval: "month"), change_billing_path(plan: "growth", interval: "month"), manage_billing_path ].each do |path|
        post path
        assert_redirected_to billing_path
      end
      assert_empty @stripe.calls
    end
  end

  test "a locked organization says so on every page and can still get to billing and its backups" do
    @org.update!(trial_ends_at: 2.days.ago, onboarded_at: nil)
    get billing_path
    assert_response :success, "billing must be reachable before setup is finished"
    @org.update!(onboarded_at: Time.current)
    get backups_path
    assert_response :success
    assert_select "[data-billing-banner=locked]", text: /Your apps keep running/
  end

  test "without billing there is no page, no link and no banner" do
    ENV["STRIPE_WEBHOOK_SECRET"] = nil
    @org.update!(trial_ends_at: 1.year.ago)
    get billing_path
    assert_redirected_to root_path
    get dashboard_path
    assert_select "[data-billing-banner]", 0
    assert_select "a[href='#{billing_path}']", 0
  end

  test "an organization becomes the operator's own only when nothing can be paid for it any more" do
    admin = User.create!(email: "admin@example.com", admin: true)
    Organization.create_for(admin, name: "Ours").update!(onboarded_at: Time.current)
    checkout = -> { BillingCheckout.new(@org.reload).subscribe(Plan.find("starter"), "month", email: "o@example.com", success_url: "a", cancel_url: "b") }
    FakeStripe.during(@stripe) do
      checkout.call
      sign_in(admin)
      first = @stripe.sessions.values.sole
      @stripe.down = true
      post team_admin_organization_path(@org)
      assert_match(/Nothing was changed/, flash[:alert])
      assert @org.reload.customer?

      # Paid, and the event about it is still on its way.
      @stripe.down = false
      @stripe.pay(first["id"])
      post team_admin_organization_path(@org)
      assert_match(/Nothing was changed/, flash[:alert])
      assert @org.reload.customer?

      @stripe.subscriptions.values.sole.merge!("status" => "canceled", "ended_at" => Time.current.to_i)
      checkout.call
      post team_admin_organization_path(@org)
      refute @org.reload.customer?
      assert_equal %w[complete expired], @stripe.sessions.values.pluck("status")
      assert_match(/does not need a plan/, assert_raises(BillingCheckout::Refused) { checkout.call }.message)
    end
  end

  # Stripe takes the money for a checkout whatever this instance is set to by then.
  test "an open checkout is closed also when Stripe's list is behind, and when billing was switched off" do
    admin = User.create!(email: "admin@example.com", admin: true)
    Organization.create_for(admin, name: "Ours").update!(onboarded_at: Time.current)
    [ -> { @stripe.behind = true }, -> { @stripe.behind = false; ENV["STRIPE_WEBHOOK_SECRET"] = nil } ].each do |circumstance|
      ENV.update(BillingTestKeys)
      @org.reload.update!(signup_source: "customer")
      FakeStripe.during(@stripe) do
        BillingCheckout.new(@org).subscribe(Plan.find("starter"), "month", email: "o@example.com", success_url: "a", cancel_url: "b")
        circumstance.call
        sign_in(admin)
        post team_admin_organization_path(@org)
      end
      refute @org.reload.customer?
      assert_equal [ "expired" ], @stripe.sessions.values.pluck("status").uniq
    end

    # Without the key there is nobody to ask, and a checked card is no purchase.
    calls = @stripe.calls.size
    FakeStripe.during(@stripe) do
      ENV["STRIPE_SECRET_KEY"] = nil
      BillingCheckout.new(@org).settle!
      ENV["STRIPE_SECRET_KEY"] = "sk_test_x"
      BillingCheckout.new(Organization.create!(name: "Card only", stripe_customer_id: "cus_9")).settle!
    end
    assert_equal calls, @stripe.calls.size
  end

  test "an admin gives a plan without Stripe, but not on top of one that is charged" do
    admin = User.create!(email: "admin@example.com", admin: true)
    Organization.create_for(admin, name: "Ours").update!(onboarded_at: Time.current)
    sign_in(admin)
    patch plan_admin_organization_path(@org), params: { complimentary_plan: "business", complimentary_until: "" }
    assert Billing.standing(@org.reload).complimentary?
    get admin_organization_path(@org)
    assert_match "Business, free of charge", response.body

    patch plan_admin_organization_path(@org), params: { complimentary_plan: "" }
    assert Billing.standing(@org.reload).trial?
    @org.create_subscription!(stripe_id: "sub_1", status: "active", plan: "starter", interval: "month", amount: 1500, currency: "usd")
    patch plan_admin_organization_path(@org), params: { complimentary_plan: "business" }
    assert_nil @org.reload.complimentary_plan
  end
end
