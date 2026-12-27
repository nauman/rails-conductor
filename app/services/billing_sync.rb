# Copies one subscription from Stripe. Webhooks, the return from checkout and the daily
# sweep all come through here, and each asks Stripe what is true now, so it does not matter
# which arrives first or whether one is lost.
class BillingSync
  def initialize(client: StripeClient.new)
    @client = client
  end

  # Returns the outcome in a few words, for the event log.
  #
  # Stripe is asked with the lock held. Asked before it, an answer could wait while a newer
  # one is written, and then overwrite that.
  def call(organization, stripe_id)
    under_lock(organization) do
      found = @client.get("/v1/subscriptions/#{stripe_id}")
      next "belongs to another customer" unless found["customer"] == organization.stripe_customer_id

      outcome = store(organization, found)
      organization.subscription.paid? ? outcome : [ outcome, take_up_another(organization) ].compact.join(", ")
    end
  end

  # What the daily sweep does: the subscription we know of, and one we may not know of. An
  # organization must not stay locked while Stripe charges it.
  def refresh(organization)
    known = organization.subscription&.stripe_id
    return call(organization, known) if known

    under_lock(organization) { take_up_another(organization) || "no subscription" }
  end

  # Subscriptions Stripe has for this organization that it would charge for.
  def live(organization)
    return [] if organization.stripe_customer_id.blank?

    @client.get("/v1/subscriptions", customer: organization.stripe_customer_id, limit: 10)
           .fetch("data").select { |found| Subscription::LIVE.include?(found["status"]) }
  end

  private

  def under_lock(organization, &work)
    outcome = Billing.lock(organization) { organization.reload && work.call }
    BillingNotices.new(organization.reload).deliver_due
    outcome
  end

  # Any that is live in place of one that ended, but only a paid one in place of one that has
  # not: that one's days of grace are still running.
  def take_up_another(organization)
    known = organization.subscription
    others = live(organization).reject { |found| found["id"] == known&.stripe_id }
    others.select! { |found| Subscription::PAID.include?(found["status"]) } if known&.live?
    other = others.first or return
    "now #{other['id']}: #{store(organization, other)}"
  end

  def store(organization, found)
    subscription = organization.subscription || organization.build_subscription
    if subscription.stripe_id.present? && subscription.stripe_id != found["id"]
      # An old subscription's last events must not overwrite the one in use.
      return "older subscription, ignored" unless Subscription::LIVE.include?(found["status"])

      in_use = (status_of(subscription.stripe_id) if subscription.live?)
      if Subscription::LIVE.include?(in_use)
        Rails.logger.error("[billing] organization #{organization.id} has two live subscriptions: #{subscription.stripe_id}, #{found['id']}")
        replaces = Subscription::PAID.include?(found["status"]) && !Subscription::PAID.include?(in_use)
        return "second live subscription: refund and cancel one in Stripe" unless replaces
      end
      subscription.ended_at = nil
      subscription.past_due_since = unpaid_since(found)
    end

    subscription.update!(attributes(subscription, found))
    subscription.status
  end

  # Our copy says so. The event that it ended may still be on its way, or lost.
  def status_of(stripe_id)
    @client.get("/v1/subscriptions/#{stripe_id}")["status"]
  rescue StripeClient::Error => e
    raise unless e.code == "resource_missing"
    nil
  end

  def attributes(subscription, found)
    item = found.dig("items", "data", 0) || {}
    price = item["price"] || {}
    status = found.fetch("status")
    {
      stripe_id: found.fetch("id"), status: status,
      plan: price.dig("metadata", "conductor_plan") || found.dig("metadata", "conductor_plan"),
      interval: price.dig("recurring", "interval"), amount: price["unit_amount"], currency: price["currency"],
      current_period_end: time(item["current_period_end"]),
      cancel_at: time(found["cancel_at"]) || (time(item["current_period_end"]) if found["cancel_at_period_end"]),
      ended_at: time(found["ended_at"]),
      past_due_since: past_due_since(subscription, status)
    }
  end

  # Of one that takes another's place. It is no news that this one is unpaid, so there are no
  # new days of grace, only what is left of them since the period nobody paid for began.
  def unpaid_since(found)
    return unless %w[past_due unpaid].include?(found["status"])

    [ time(found.dig("items", "data", 0, "current_period_start")), Plan.grace_days.ago ].compact.max
  end

  # From the first time we hear of it until a payment goes through. A subscription Stripe
  # gives up on keeps the date, so the days promised after a failed payment still count.
  def past_due_since(subscription, status)
    return if Subscription::PAID.include?(status)
    return subscription.past_due_since unless %w[past_due unpaid].include?(status)

    subscription.past_due_since || Time.current
  end

  def time(seconds) = (Time.zone.at(seconds) if seconds)
end
