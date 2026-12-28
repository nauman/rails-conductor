require "test_helper"

class PublicPagesTest < ActionDispatch::IntegrationTest
  LEGAL = { "LEGAL_NAME" => "Example Pty Ltd", "LEGAL_ADDRESS" => "1 Example St", "LEGAL_LAW" => "Example State", "SUPPORT_EMAIL" => "help@example.com" }.freeze
  BILLING = { "STRIPE_SECRET_KEY" => "sk_test_x", "STRIPE_WEBHOOK_SECRET" => "whsec_x" }.freeze
  NAMES = LEGAL.keys + BILLING.keys + %w[SIGNUP_MODE SIGNUP_TERMS_URL STRIPE_PUBLISHABLE_KEY]

  setup { @before = NAMES.index_with { |name| ENV[name] } }
  teardown { ENV.update(@before) }

  def with(settings) = ENV.update(NAMES.index_with { nil }.merge(settings))

  def sign_in(user)
    session_record = Passwordless::Session.create!(authenticatable: user)
    get "/users/sign_in/#{session_record.to_param}/#{session_record.token}"
  end

  test "a self-hosted install has none of the service's pages, and no link to them" do
    with({})
    [ pricing_path, terms_path, privacy_path ].each do |path|
      get path
      assert_response :not_found, path
    end
    get root_path
    assert_response :success
    assert_select "a[href='/pricing'], a[href='/terms'], a[href='/privacy'], a[href='/signup'], a[href^='mailto:']", 0
  end

  test "the hosted service shows them all, linked from the front page" do
    with(LEGAL.merge(BILLING).merge("SIGNUP_MODE" => "open"))
    get root_path
    %w[/pricing /terms /privacy /signup mailto:help@example.com].each { |href| assert_select "a[href='#{href}']", { minimum: 1 }, href }

    get pricing_path
    assert_select "[data-plan]", 3
    assert_match "Storage is not included", response.body
    assert_match "your own Cloudflare R2, Wasabi or Amazon S3 account, and pay that provider directly", response.body
    assert_select "[data-plan=starter]", text: /\$15.*2 servers.*3 people/m
    assert_select "[data-plan=business] a[href='/signup']"
    get pricing_path(interval: "year")
    assert_select "[data-plan=growth]", text: /\$390/

    [ terms_path, privacy_path ].each do |path|
      get path
      assert_response :success
      assert_match "Example Pty Ltd", response.body
      refute_match(/Draft|\[LEGAL|\[SUPPORT/, response.body)
    end
  end

  test "both pages promise the same refund, and speak of tax only when it is charged" do
    [ nil, "1" ].each do |tax|
      with(LEGAL.merge(BILLING).merge("STRIPE_TAX" => tax))
      [ pricing_path, terms_path ].each do |path|
        get path
        assert_match(/within 14 days of your first payment.* we refund it in full/, response.body.squish)
        assert_equal !tax.nil?, response.body.include?("Tax may be added")
      end
    end
  end

  test "without open sign-up, pricing says how to ask" do
    with(LEGAL.merge(BILLING))
    get pricing_path
    assert_select "[data-plan=starter] a[href^='mailto:help@example.com']"
  end

  test "until every blank is filled in, only an admin can read the drafts" do
    with(LEGAL.merge("LEGAL_ADDRESS" => nil))
    get terms_path
    assert_response :not_found

    member = User.create!(email: "member@example.com")
    Organization.create_for(member, name: "Acme").update!(onboarded_at: Time.current)
    sign_in(member)
    get terms_path
    assert_response :not_found

    reset!
    admin = User.create!(email: "admin@example.com", admin: true)
    Organization.create_for(admin, name: "Ours").update!(onboarded_at: Time.current)
    sign_in(admin)
    get privacy_path
    assert_response :success
    assert_match "Only admins can see this", response.body
    assert_match "[LEGAL_ADDRESS: a postal address]", response.body
  end

  test "sign-up links to the terms and says what the trial is" do
    User.create!(email: "admin@example.com", admin: true)
    with(LEGAL.merge(BILLING).merge("SIGNUP_MODE" => "open"))
    get signup_path
    assert_select "a[href='/terms']"
    assert_match "Free for 14 days", response.body
    refute_match "Free while we launch", response.body
    ENV["SIGNUP_TERMS_URL"] = "https://example.com/terms"
    get signup_path
    assert_select "form a[href='https://example.com/terms']"
  end
end
