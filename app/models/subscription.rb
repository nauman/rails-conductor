# An organization's Stripe subscription, as Stripe last described it. BillingSync writes it.
class Subscription < ApplicationRecord
  # Stripe will go on charging for it.
  LIVE = %w[active trialing past_due unpaid paused].freeze
  PAID = %w[active trialing].freeze

  belongs_to :organization
  scope :live, -> { where(status: LIVE) }

  def live? = LIVE.include?(status)
  def never_started? = status.to_s.start_with?("incomplete")
  def paid? = PAID.include?(status)
  def plan_record = Plan.find(plan)
  def price = "#{Plan.format(amount, currency)} a #{interval}"
end
