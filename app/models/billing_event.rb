# A webhook event from Stripe, kept so a repeat is not handled twice. Only the ids are
# kept: what happened is asked from Stripe again, because events arrive out of order.
class BillingEvent < ApplicationRecord
  validates :stripe_id, :kind, presence: true
  scope :unprocessed, -> { where(processed_at: nil) }

  def finish(outcome) = update!(processed_at: Time.current, outcome: outcome.to_s.first(250))
end
