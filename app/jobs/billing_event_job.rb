# Handles one stored webhook event. Fails loudly and tries again when Stripe cannot be
# reached; the daily sweep covers whatever is still missed.
class BillingEventJob < ApplicationJob
  queue_as :default
  retry_on StripeClient::Error, EdgeLock::Busy, wait: :polynomially_longer, attempts: 8

  def perform(id)
    event = BillingEvent.find_by(id: id)
    return if event.nil? || event.processed_at

    organization = Organization.find_by(stripe_customer_id: event.customer) if event.customer.present?
    return event.finish("no organization has this customer") unless organization
    return event.finish("about no subscription") if event.subscription.blank?

    event.finish(BillingSync.new.call(organization, event.subscription))
  end
end
