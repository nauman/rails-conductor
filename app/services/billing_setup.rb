# Puts config/plans.yml into a Stripe account: a product per plan, a price per interval, and
# the two versions of the customer portal. Run by `bin/rails billing:setup`.
class BillingSetup
  def initialize(client: StripeClient.new(setup: true), url: nil)
    @client = client
    @url = url
  end

  def call(&say)
    @say = say || ->(_) { }
    prices = Plan.all.index_with { |plan| product(plan) && Plan::INTERVALS.map { |interval| price(plan, interval) } }
    portal("manage", manage_features)
    portal("change", change_features(prices))
  end

  private

  def product_id(plan) = "conductor_#{plan.key}"

  def product(plan)
    fields = { name: "Conductor #{plan.name}", description: plan.pitch, metadata: { conductor_plan: plan.key } }
    begin
      @client.get("/v1/products/#{product_id(plan)}")
      @client.post("/v1/products/#{product_id(plan)}", **fields)
    rescue StripeClient::Error => e
      raise unless e.code == "resource_missing"

      @client.post("/v1/products", **fields, id: product_id(plan))
      @say.call("product #{plan.name}: made")
    end
    true
  end

  def price(plan, interval)
    key = plan.lookup_key(interval)
    found = @client.get("/v1/prices", lookup_keys: [ key ], active: true, limit: 1).fetch("data").first
    @say.call("price #{plan.name}, #{plan.price(interval)} a #{interval}: #{found ? 'already there' : 'made'}")
    return found["id"] if found

    @client.post("/v1/prices", product: product_id(plan), currency: Plan.currency, unit_amount: plan.amount(interval),
                 recurring: { interval: interval }, lookup_key: key, tax_behavior: "exclusive",
                 metadata: { conductor_plan: plan.key }).fetch("id")
  end

  def portal(purpose, features)
    fields = { features: features, metadata: { conductor: purpose },
               business_profile: { privacy_policy_url: (@url && "#{@url}/privacy"), terms_of_service_url: (@url && "#{@url}/terms") }.compact }
    found = @client.get("/v1/billing_portal/configurations", active: true, limit: 100).fetch("data")
                   .find { |configuration| configuration.dig("metadata", "conductor") == purpose }
    @client.post([ "/v1/billing_portal/configurations", found && found["id"] ].compact.join("/"), **fields)
    @say.call("customer portal (#{purpose}): #{found ? 'updated' : 'made'}")
  end

  def manage_features
    { payment_method_update: { enabled: true }, invoice_history: { enabled: true },
      customer_update: { enabled: true, allowed_updates: %w[email name address tax_id] },
      subscription_cancel: { enabled: true, mode: "at_period_end", cancellation_reason: { enabled: true, options: %w[too_expensive missing_features switched_service unused other] } } }
  end

  # Only reached through BillingCheckout#change, which has checked the plan fits.
  def change_features(prices)
    { payment_method_update: { enabled: true },
      subscription_update: {
        enabled: true, default_allowed_updates: %w[price], proration_behavior: "always_invoice",
        products: prices.map { |plan, ids| { product: product_id(plan), prices: ids } },
        schedule_at_period_end: { conditions: [ { type: "decreasing_item_amount" }, { type: "shortening_interval" } ] }
      } }
  end
end
