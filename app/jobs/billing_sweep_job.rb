# Once a day: start trials that have not started, ask Stripe about every subscription (a
# webhook may have been lost, also the first one), and send the emails that are due.
class BillingSweepJob < ApplicationJob
  queue_as :default

  def perform
    return unless Billing.enabled?

    Organization.where(signup_source: Organization::OUTSIDE_SOURCES).includes(:subscription).find_each do |organization|
      Billing.start_trial!(organization)
      if organization.stripe_customer_id.present?
        BillingSync.new.refresh(organization)
      else
        BillingNotices.new(organization).deliver_due
      end
    rescue StandardError => e
      Rails.logger.error("[billing] sweep of organization #{organization.id}: #{e.class}: #{e.message}")
    end
  end
end
