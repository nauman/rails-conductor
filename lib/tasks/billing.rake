namespace :billing do
  # Makes the products, prices and portal settings in Stripe that config/plans.yml describes.
  # Safe to run again: it adds what is missing and never changes an amount in use.
  #
  #   bin/rails billing:setup                 (with a sk_test_ key)
  #   LIVE=yes bin/rails billing:setup        (with a live key; makes them for real)
  desc "Create the plans in Stripe from config/plans.yml"
  task setup: :environment do
    if StripeClient.live? && ENV["LIVE"] != "yes"
      abort "STRIPE_SECRET_KEY is a live key. To set up the live account, run it again with LIVE=yes."
    end
    BillingSetup.new(url: ENV["APP_HOST"].presence && "https://#{ENV['APP_HOST']}").call { |line| puts line }
  rescue StripeClient::Error => e
    abort "Stripe refused: #{e.message}"
  end
end
