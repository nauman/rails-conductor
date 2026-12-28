class CreateBilling < ActiveRecord::Migration[8.1]
  def change
    change_table :organizations, bulk: true do |t|
      t.datetime :trial_ends_at
      t.string :complimentary_plan
      t.date :complimentary_until
      t.string :stripe_checkout_session_id
      t.jsonb :billing_notices, null: false, default: {} # which emails went out, and when
      t.index :stripe_customer_id, unique: true
    end

    # What Stripe last said about an organization's subscription.
    create_table :subscriptions do |t|
      t.references :organization, null: false, foreign_key: true, index: { unique: true }
      t.string :stripe_id, null: false, index: { unique: true }
      t.string :status, null: false
      t.string :plan
      t.string :interval
      t.integer :amount
      t.string :currency
      t.datetime :current_period_end
      t.datetime :cancel_at
      t.datetime :past_due_since
      t.datetime :ended_at
      t.timestamps
    end

    # One row per webhook event, so an event Stripe sends twice is handled once.
    create_table :billing_events do |t|
      t.string :stripe_id, null: false, index: { unique: true }
      t.string :kind, null: false
      t.string :customer
      t.string :subscription
      t.datetime :processed_at
      t.string :outcome
      t.timestamps
    end
  end
end
