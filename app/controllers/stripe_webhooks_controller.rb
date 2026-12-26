# Stripe tells us something happened. The signature proves it was Stripe; what happened is
# then asked from Stripe, not read from the message.
class StripeWebhooksController < ActionController::API
  TOLERANCE = 5.minutes
  MAX_BYTES = 512.kilobytes
  KINDS = %w[
    checkout.session.completed
    customer.subscription.created customer.subscription.updated customer.subscription.deleted
    customer.subscription.paused customer.subscription.resumed
    invoice.paid invoice.payment_failed
  ].freeze

  def create
    return head(:not_found) unless Billing.enabled?
    return head(:content_too_large) if request.content_length.to_i > MAX_BYTES

    payload = request.raw_post
    return head(:bad_request) unless self.class.genuine?(payload, request.headers["Stripe-Signature"])

    event = JSON.parse(payload)
    return head(:ok) unless KINDS.include?(event["type"]) && event["livemode"] == StripeClient.live?

    keep(event)
    head :ok
  rescue JSON::ParserError
    head :bad_request
  end

  # Stripe signs "<time>.<body>" and may send several v1 signatures while a secret is being
  # replaced. An old message is refused so a captured one cannot be played again.
  def self.genuine?(payload, header, secret: ENV["STRIPE_WEBHOOK_SECRET"], now: Time.current)
    parts = header.to_s.split(",").map { |part| part.strip.split("=", 2) }
    time = parts.assoc("t")&.last.to_s
    return false unless secret.present? && time.match?(/\A\d{1,12}\z/) && (now.to_i - time.to_i).abs <= TOLERANCE

    expected = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{time}.#{payload}")
    parts.any? { |name, value| name == "v1" && ActiveSupport::SecurityUtils.secure_compare(expected, value.to_s) }
  end

  private

  # Queued again when Stripe sends it again and it is still unhandled: the first job may
  # have been lost with the process.
  def keep(event)
    object = event.dig("data", "object") || {}
    subscription = object["object"] == "subscription" ? object["id"] : object["subscription"] || object.dig("parent", "subscription_details", "subscription")
    stored = BillingEvent.create_or_find_by!(stripe_id: event.fetch("id")) do |row|
      row.kind = event["type"]
      row.customer = object["customer"]
      row.subscription = subscription
    end
    BillingEventJob.perform_later(stored.id) unless stored.processed_at
  end
end
