require "test_helper"

# config/deploy.yml as Kamal reads it. Kamal refuses to deploy when a secret it is told
# about cannot be found, so the optional ones may only be listed when they are set.
class OptionalDeploySettingsTest < ActiveSupport::TestCase
  OPTIONAL = %w[STRIPE_SECRET_KEY STRIPE_WEBHOOK_SECRET TURNSTILE_SECRET_KEY].freeze

  def rendered(env)
    before = env.keys.index_with { |key| ENV[key] }
    ENV.update(env)
    YAML.safe_load(ERB.new(Rails.root.join("config/deploy.yml").read).result, aliases: true, permitted_classes: [ Symbol ])["env"]
  ensure
    ENV.update(before)
  end

  test "without hosted settings, none is passed on" do
    env = rendered((OPTIONAL + %w[SIGNUP_MODE STRIPE_PUBLISHABLE_KEY]).index_with { nil })
    assert_empty env["secret"] & OPTIONAL
    assert_empty env["clear"].keys & %w[SIGNUP_MODE STRIPE_PUBLISHABLE_KEY]
    assert_includes env["secret"], "CONDUCTOR_MCP_TOKEN"
  end

  test "what is set is passed on, secrets by name only" do
    env = rendered("STRIPE_SECRET_KEY" => "sk_test_secret", "STRIPE_WEBHOOK_SECRET" => "", "SIGNUP_MODE" => "open", "LEGAL_ADDRESS" => "1 A: \"B\" St")
    assert_equal [ "STRIPE_SECRET_KEY" ], env["secret"] & OPTIONAL
    assert_equal [ "open", "1 A: \"B\" St" ], env["clear"].values_at("SIGNUP_MODE", "LEGAL_ADDRESS")
    refute_includes env.to_s, "sk_test_secret"
  end

  test "every optional secret has a line where Kamal looks for it, and CI passes it in" do
    secrets = Rails.root.join(".kamal/secrets").read
    workflow = Rails.root.join(".github/workflows/deploy.yml").read
    OPTIONAL.each do |name|
      assert_match(/^#{name}=\$#{name}$/, secrets)
      assert_includes workflow, "#{name}: ${{ secrets.#{name} }}"
    end
  end
end
