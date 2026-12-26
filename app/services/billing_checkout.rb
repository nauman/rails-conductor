# Sends an owner to Stripe's own pages: to subscribe, to change plan, or to manage the
# card, invoices and cancellation. Each method returns the address to go to.
class BillingCheckout
  class Refused < StandardError; end

  def initialize(organization, client: StripeClient.new)
    @organization = organization
    @client = client
  end

  def subscribe(plan, interval, email:, success_url:, cancel_url:)
    fits!(plan)
    refuse_a_second_subscription!
    price = price_for(plan, interval)
    customer = customer_id(email)
    close_previous_checkout

    session = @client.post("/v1/checkout/sessions",
      mode: "subscription", customer: customer, client_reference_id: @organization.id,
      line_items: [ { price: price["id"], quantity: 1 } ],
      subscription_data: { metadata: { organization_id: @organization.id, conductor_plan: plan.key } },
      automatic_tax: ({ enabled: true } if tax?), customer_update: ({ address: "auto", name: "auto" } if tax?),
      tax_id_collection: ({ enabled: true } if tax?),
      success_url: success_url, cancel_url: cancel_url)
    @organization.update!(stripe_checkout_session_id: session.fetch("id"))
    session.fetch("url")
  end

  # Stripe shows what will be charged now and asks to confirm. A smaller plan starts at the
  # end of the paid period (set in the portal configuration, `billing:setup`).
  def change(plan, interval, return_url:)
    fits!(plan)
    current = @client.get("/v1/subscriptions/#{live_subscription!.stripe_id}")
    price = price_for(plan, interval)
    item = current.dig("items", "data", 0)
    raise Refused, "That is the plan you have." if item.dig("price", "id") == price["id"]

    portal("change", return_url, flow_data: {
      type: "subscription_update_confirm",
      subscription_update_confirm: { subscription: current["id"], items: [ { id: item["id"], price: price["id"], quantity: 1 } ] },
      after_completion: { type: "redirect", redirect: { return_url: return_url } }
    })
  end

  def manage(return_url:)
    raise Refused, "There is nothing to manage yet. Choose a plan first." if @organization.stripe_customer_id.blank?

    portal("manage", return_url)
  end

  # Before the organization is deleted: nothing may be paid afterwards for something that is
  # gone, and what Stripe says about a subscription counts, not our copy of it.
  def settle!
    return if @organization.stripe_customer_id.blank?

    close_previous_checkout
    sync = BillingSync.new(client: @client)
    found = sync.live(@organization).first
    sync.call(@organization, found["id"]) if found
    @organization.reload
  end

  private

  def tax? = ENV["STRIPE_TAX"] == "1"

  def fits!(plan)
    servers = @organization.servers.count
    return if plan.covers_servers?(servers)

    raise Refused, "#{plan.name} covers #{plan.servers} servers and you have #{servers}. Remove some first, or pick a larger plan."
  end

  def live_subscription!
    subscription = @organization.subscription
    raise Refused, "There is no subscription to change. Choose a plan." unless subscription&.live?
    return subscription if subscription.paid?

    raise Refused, "The last payment did not go through. Update the card first, then change the plan."
  end

  # Asked from Stripe, not only from our copy: two tabs must not end in two subscriptions.
  def refuse_a_second_subscription!
    sync = BillingSync.new(client: @client)
    found = sync.live(@organization).first or return
    sync.call(@organization, found["id"])
    raise Refused, "You already have a subscription. Change its plan instead."
  end

  # A checkout left open in another tab could still be paid.
  def close_previous_checkout
    previous = @organization.stripe_checkout_session_id or return

    @client.post("/v1/checkout/sessions/#{previous}/expire")
  rescue StripeClient::Error => e
    # Already expired is fine. Already paid is not: that one has a subscription by now.
    session = @client.get("/v1/checkout/sessions/#{previous}")
    raise Refused, "A payment for this account is being processed. Reload this page in a minute." if session["status"] == "complete" && session["subscription"].present? && @organization.subscription&.stripe_id != session["subscription"]
    raise e if session["status"] == "open"
  end

  def customer_id(email)
    return @organization.stripe_customer_id if @organization.stripe_customer_id.present?

    customer = @client.post("/v1/customers", email: email, name: @organization.name, metadata: { organization_id: @organization.id },
                            once: "conductor-customer-#{@organization.id}-#{@organization.created_at.to_i}")
    @organization.update!(stripe_customer_id: customer.fetch("id"))
    customer["id"]
  end

  # The price in Stripe must be the one the page shows.
  def price_for(plan, interval)
    raise Refused, "Choose monthly or yearly." unless Plan::INTERVALS.include?(interval)

    price = @client.get("/v1/prices", lookup_keys: [ plan.lookup_key(interval) ], active: true, limit: 1).fetch("data").first
    raise Refused, "This plan is not for sale yet. Please contact support." if price.nil?
    return price if price["unit_amount"] == plan.amount(interval) && price["currency"] == Plan.currency &&
                    price.dig("recurring", "interval") == interval && price.dig("recurring", "interval_count") == 1

    Rails.logger.error("[billing] Stripe price #{price['id']} does not match config/plans.yml for #{plan.key}/#{interval}")
    raise Refused, "The price in our payment system does not match this page, so nothing was started. Please contact support."
  end

  def portal(purpose, return_url, **options)
    configuration = @client.get("/v1/billing_portal/configurations", active: true, limit: 100).fetch("data")
                           .find { |found| found.dig("metadata", "conductor") == purpose }
    raise Refused, "Billing is not fully set up on this instance. Please contact support." if configuration.nil?

    @client.post("/v1/billing_portal/sessions", customer: @organization.stripe_customer_id,
                 configuration: configuration["id"], return_url: return_url, **options).fetch("url")
  end
end
