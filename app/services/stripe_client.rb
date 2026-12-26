require "net/http"
require "json"

# Calls Stripe for subscriptions. It can reach only the calls listed here. None of them
# takes a payment by itself: money moves when the customer confirms on Stripe's own page.
# The card check at sign-up has its own, narrower client (StripeCardCheck).
class StripeClient
  class Error < StandardError
    attr_reader :code

    def initialize(message, code: nil)
      super(message)
      @code = code
    end
  end

  API = "https://api.stripe.com".freeze
  VERSION = "2026-12-16.endive".freeze
  ID = "[A-Za-z0-9_]+".freeze
  ALLOWED = [
    [ "POST", %r{\A/v1/customers\z} ],
    [ "POST", %r{\A/v1/checkout/sessions\z} ],
    [ "GET",  %r{\A/v1/checkout/sessions\z} ],
    [ "GET",  %r{\A/v1/checkout/sessions/cs_#{ID}\z} ],
    [ "POST", %r{\A/v1/checkout/sessions/cs_#{ID}/expire\z} ],
    [ "POST", %r{\A/v1/billing_portal/sessions\z} ],
    [ "GET",  %r{\A/v1/billing_portal/configurations\z} ],
    [ "GET",  %r{\A/v1/subscriptions\z} ],
    [ "GET",  %r{\A/v1/subscriptions/sub_#{ID}\z} ],
    [ "GET",  %r{\A/v1/prices\z} ]
  ].freeze
  # `billing:setup` only.
  SETUP = [
    [ "GET",  %r{\A/v1/products/#{ID}\z} ],
    [ "POST", %r{\A/v1/products\z} ],
    [ "POST", %r{\A/v1/products/#{ID}\z} ],
    [ "POST", %r{\A/v1/prices\z} ],
    [ "POST", %r{\A/v1/billing_portal/configurations(/bpc_#{ID})?\z} ]
  ].freeze

  def self.live?(key = ENV["STRIPE_SECRET_KEY"]) = key.to_s.match?(/\A[a-z]k_live_/)

  def initialize(http: nil, setup: false)
    @http = http || method(:perform)
    @allowed = setup ? ALLOWED + SETUP : ALLOWED
  end

  def get(path, **params) = request("GET", path, params)

  # `once` makes a repeat of the same request give the first answer, not a second object.
  def post(path, once: SecureRandom.uuid, **params) = request("POST", path, params, once)

  private

  def request(verb, path, params = {}, once = nil)
    raise Error, "refused Stripe call #{verb} #{path}" unless @allowed.any? { |v, pattern| v == verb && pattern.match?(path) }
    raise Error, "Billing is not configured on this instance." if ENV["STRIPE_SECRET_KEY"].blank?

    status, body = @http.call(verb, path, params, once)
    json = JSON.parse(body.to_s)
    return json if status.to_i.between?(200, 299)

    raise Error.new(json.dig("error", "message") || "Stripe returned #{status}", code: json.dig("error", "code"))
  rescue JSON::ParserError
    raise Error, "Stripe returned an unreadable response"
  rescue SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, EOFError => e
    raise Error, "Stripe could not be reached (#{e.class})."
  end

  def perform(verb, path, params, once)
    uri = URI("#{API}#{path}")
    query = self.class.encode(params)
    uri.query = query if verb == "GET" && query.present?
    request = verb == "GET" ? Net::HTTP::Get.new(uri) : Net::HTTP::Post.new(uri)
    request.basic_auth(ENV["STRIPE_SECRET_KEY"], "")
    request["Stripe-Version"] = VERSION
    request["Idempotency-Key"] = once if once
    if verb == "POST"
      request.body = query
      request["Content-Type"] = "application/x-www-form-urlencoded"
    end
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 20) { |http| http.request(request) }
    [ response.code, response.body ]
  end

  # {a: {b: [1]}} → a[b][0]=1, the way Stripe reads nested values.
  def self.encode(params) = URI.encode_www_form(flatten(params))

  def self.flatten(value, name = nil)
    case value
    when Hash then value.flat_map { |key, inner| flatten(inner, name ? "#{name}[#{key}]" : key.to_s) }
    when Array then value.each_with_index.flat_map { |inner, index| flatten(inner, "#{name}[#{index}]") }
    when nil then []
    else [ [ name, value.to_s ] ]
    end
  end
end
