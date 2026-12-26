# Who runs this instance as a service, from its settings. A self-hosted install sets none of
# it, and then has no pricing, terms or privacy page.
module Site
  LEGAL = { "LEGAL_NAME" => "who provides the service", "LEGAL_ADDRESS" => "a postal address",
            "LEGAL_LAW" => "whose law applies, such as a state and country", "SUPPORT_EMAIL" => "an address for questions" }.freeze

  module_function

  def support_email = ENV["SUPPORT_EMAIL"].presence
  def legal(name) = ENV[name].presence || "[#{name}: #{LEGAL.fetch(name)}]"

  def tax? = ENV["STRIPE_TAX"] == "1"

  # The terms and the privacy policy go public once all four are filled in.
  def legal_ready? = LEGAL.keys.all? { |name| ENV[name].present? }

  # Terms kept somewhere else win.
  def terms_url = ENV["SIGNUP_TERMS_URL"].presence || ("/terms" if legal_ready?)
end
