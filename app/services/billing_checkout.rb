# Sends an owner to Stripe's own pages: to subscribe, to change plan, or to manage the
# card, invoices and cancellation. Each method returns the address to go to.
class BillingCheckout
  class Refused < StandardError; end

  STILL_CHARGED = "Cancel the subscription on the Billing page first, so that you are not charged again.".freeze

  def initialize(organization, client: StripeClient.new)
    @organization = organization
    @client = client
  end

  # One at a time for an organization: two tabs, or two owners, must not leave two checkouts
  # that can both be paid.
  def subscribe(plan, interval, email:, success_url:, cancel_url:)
    exclusively do
      raise Refused, "#{@organization.name} does not need a plan any more." unless Billing.applies_to?(@organization)

      fits!(plan)
      refuse_a_second_subscription!
      price = price_for(plan, interval)
      customer = customer_id(email)
      close_open_checkouts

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

  # Before nobody looks at its billing any more: nothing may be paid after that, and what
  # Stripe says about a subscription counts, not our copy of it. Also when billing has been
  # switched off here since: Stripe still takes the money.
  def settle!
    exclusively do
      next unless anything_at_stripe?

      close_open_checkouts
      sync = BillingSync.new(client: @client)
      live = sync.live(@organization)
      sync.call(@organization, live.first["id"]) if live.any?
      @organization.reload
      # Not only the one we keep a copy of: somebody can have made a second one in Stripe.
      raise Refused, STILL_CHARGED if live.any? { |found| !found["cancel_at"] && !found["cancel_at_period_end"] }
    end
  end

  private

  # Without the key nobody can be asked. A customer on an instance that never sold anything
  # is a checked card.
  def anything_at_stripe?
    return false if @organization.stripe_customer_id.blank? || ENV["STRIPE_SECRET_KEY"].blank?

    Billing.enabled? || @organization.stripe_checkout_session_id.present? || @organization.subscription.present?
  end

  def tax? = ENV["STRIPE_TAX"] == "1"

  def fits!(plan)
    servers = @organization.servers.count
    unless plan.covers_servers?(servers)
      raise Refused, "#{plan.name} covers #{plan.servers} servers and you have #{servers}. " +
                     (Plan.all.any? { |other| other.covers_servers?(servers) } ? "Remove some first, or pick a larger plan." : "Please contact support for a plan of that size.")
    end

    people = TenantLimits.people(@organization)
    return if plan.covers_people?(people)

    raise Refused, "#{plan.name} covers #{plan.people} people and you have #{people}, open invitations included. " \
                   "Remove some first, or pick a larger plan."
  end

  def live_subscription!
    subscription = @organization.subscription
    raise Refused, "There is no subscription to change. Choose a plan." unless subscription&.live?
    return subscription if subscription.paid?

    raise Refused, "The last payment did not go through. Update the card first, then change the plan."
  end

  # Asked from Stripe, not only from our copy: two tabs must not end in two subscriptions. And
  # not only from its list, which can be behind the event that told us of a new one.
  def refuse_a_second_subscription!
    sync = BillingSync.new(client: @client)
    listed = sync.live(@organization).first
    known = @organization.subscription
    id = listed&.fetch("id") || (known.stripe_id if known&.live?) or return
    sync.call(@organization, id)
    raise Refused, "You already have a subscription. Change its plan instead." if listed || @organization.subscription.live?
  end

  def exclusively
    Billing.lock(@organization) do
      @organization.reload
      yield
    end
  rescue EdgeLock::Busy
    raise Refused, "Another change to your plan is still being made. Please try again in a minute."
  rescue ActiveRecord::RecordNotFound
    raise Refused, "This organization has been deleted."
  end

  # A checkout left open in another tab could still be paid. Asked from Stripe: one whose
  # answer got lost is open there, and nobody here ever heard of it. The one we know is looked
  # at last: paid any earlier than that, it is in no list of open ones. And the list can be
  # behind, so it is closed then if it is still open.
  def close_open_checkouts
    open = @client.get("/v1/checkout/sessions", customer: @organization.stripe_customer_id, status: "open", limit: 100).fetch("data")
    open.each { |session| close(session) }
    refuse_while_paying!
  rescue StripeClient::Error
    refuse_while_paying! # it was paid at this very moment
    raise
  end

  def close(session) = @client.post("/v1/checkout/sessions/#{session.fetch("id")}/expire")

  # Paid, and the subscription is not in Stripe's list yet.
  def refuse_while_paying!
    previous = @organization.stripe_checkout_session_id or return

    session = @client.get("/v1/checkout/sessions/#{previous}")
    return close(session) if session["status"] == "open"

    paid_for = session["subscription"]
    return if session["status"] != "complete" || paid_for.blank? || @organization.subscription&.stripe_id == paid_for || over?(paid_for)

    raise Refused, "A payment for this account is being processed. Reload this page in a minute."
  end

  # One that ended before another took its place on our record.
  def over?(stripe_id)
    %w[canceled incomplete_expired].include?(@client.get("/v1/subscriptions/#{stripe_id}")["status"])
  rescue StripeClient::Error => e
    raise unless e.code == "resource_missing"
    false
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
