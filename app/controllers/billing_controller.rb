# What the organization pays, and the way to Stripe's pages. Everybody in it may look; only
# an owner may spend.
class BillingController < ApplicationController
  before_action :require_billing!
  before_action :require_billing_owner!, except: :show
  rescue_from BillingCheckout::Refused, StripeClient::Error, EdgeLock::Busy, with: :refused

  def show
    @standing = Billing.standing(current_organization)
    @subscription = current_organization.subscription
    @owner = OperatorPolicy.can?(current_user, current_organization, :billing)
    @interval = Plan::INTERVALS.include?(params[:interval]) ? params[:interval] : (@subscription&.interval || "month")
  end

  def subscribe
    redirect_to checkout.subscribe(chosen_plan, params[:interval], email: current_user.email,
                                   success_url: "#{returned_billing_url}?session_id={CHECKOUT_SESSION_ID}", cancel_url: billing_url),
                allow_other_host: true, status: :see_other
  end

  def change
    redirect_to checkout.change(chosen_plan, params[:interval], return_url: returned_billing_url), allow_other_host: true, status: :see_other
  end

  def manage
    redirect_to checkout.manage(return_url: returned_billing_url), allow_other_host: true, status: :see_other
  end

  # Back from Stripe. The webhook usually got here first; asking again shows the right
  # thing if it did not.
  def returned
    id = checkout_subscription || current_organization.subscription&.stripe_id
    BillingSync.new.call(current_organization, id) if id
    paid = params[:session_id].present? && current_organization.reload.subscription&.paid?
    redirect_to billing_path, notice: ("Thank you. #{current_organization.name} is on the #{Billing.standing(current_organization).plan.name} plan." if paid)
  end

  private

  def checkout = BillingCheckout.new(current_organization)
  def chosen_plan = Plan.find(params[:plan]) || raise(BillingCheckout::Refused, "Choose one of the plans.")

  def checkout_subscription
    id = params[:session_id].to_s
    return unless id.present? && id == current_organization.stripe_checkout_session_id

    StripeClient.new.get("/v1/checkout/sessions/#{id}")["subscription"]
  end

  def require_billing!
    redirect_to root_path unless current_organization && Billing.applies_to?(current_organization)
  end

  def require_billing_owner!
    return if OperatorPolicy.can?(current_user, current_organization, :billing)

    redirect_to billing_path, alert: "Only an owner can change the plan."
  end

  def refused(error)
    Rails.logger.warn("[billing] organization #{current_organization.id}: #{error.message}")
    message = case error
    when BillingCheckout::Refused then error.message
    when EdgeLock::Busy then "Your plan is being updated. Please try again in a minute."
    else "Our payment provider could not do that: #{error.message}"
    end
    redirect_to billing_path, alert: message
  end
end
