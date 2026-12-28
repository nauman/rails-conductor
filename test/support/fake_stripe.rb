# Stripe's side of the calls Conductor makes, in memory: it keeps what is created and answers
# from that. Use as StripeClient.new(http: fake) or, for a whole request, FakeStripe.during.
class FakeStripe
  attr_reader :calls, :prices, :subscriptions, :configurations, :sessions, :products
  # behind: its list of checkouts does not have the open ones yet.
  attr_accessor :down, :behind

  def self.during(fake = new)
    original = StripeClient.instance_method(:perform)
    StripeClient.define_method(:perform) { |*arguments| fake.call(*arguments) }
    yield fake
  ensure
    StripeClient.define_method(:perform, original)
    StripeClient.send(:private, :perform)
  end

  def initialize
    @calls, @prices, @configurations = [], [], []
    @subscriptions, @sessions, @products, @customers, @once = {}, {}, {}, {}, {}
  end

  def set_up!
    BillingSetup.new(client: StripeClient.new(http: self, setup: true)).call
    calls.clear
    self
  end

  def call(verb, path, params, once = nil)
    raise Errno::ECONNREFUSED if down

    params = params.deep_stringify_keys
    calls << [ verb, path, params ]
    status, body = @once[once] ||= answer(verb, path, params) if once
    status, body = answer(verb, path, params) unless once
    [ status, body.to_json ]
  end

  # What the customer does on Stripe's page.
  def pay(session_id, status: "active")
    session = sessions.fetch(session_id)
    price = prices.find { |found| found["id"] == session["line_items"][0]["price"] }
    subscription = subscribe(session["customer"], price, status: status)
    session.merge!("status" => "complete", "subscription" => subscription["id"])
    subscription
  end

  def subscribe(customer, price, status: "active")
    id = "sub_#{subscriptions.size + 1}"
    subscriptions[id] = { "id" => id, "object" => "subscription", "customer" => customer, "status" => status, "metadata" => {},
                          "cancel_at" => nil, "cancel_at_period_end" => false, "ended_at" => nil,
                          "items" => { "data" => [ { "id" => "si_#{id}", "price" => price, "current_period_start" => Time.current.to_i, "current_period_end" => 30.days.from_now.to_i } ] } }
  end

  def requests(verb, path) = calls.select { |v, p, _| v == verb && p == path }.map(&:last)

  private

  def answer(verb, path, params)
    case [ verb, path ]
    in [ "POST", "/v1/customers" ] then keep(@customers, "cus", params)
    in [ "POST", "/v1/checkout/sessions" ] then keep(sessions, "cs_test", params.merge("status" => "open", "url" => "https://checkout.stripe.com/c/pay"))
    in [ "GET", "/v1/checkout/sessions" ] then list(behind ? [] : sessions.values.select { |row| row.slice("customer", "status") == params.slice("customer", "status") })
    in [ "GET", %r{\A/v1/checkout/sessions/(\w+)\z} ] then found(sessions[id(path)])
    in [ "POST", %r{\A/v1/checkout/sessions/(\w+)/expire\z} ] then expire(sessions[path.split("/")[-2]])
    in [ "POST", "/v1/billing_portal/sessions" ] then [ 200, { "url" => "https://billing.stripe.com/p/session" } ]
    in [ "GET", "/v1/billing_portal/configurations" ] then list(configurations)
    in [ "POST", "/v1/billing_portal/configurations" ] then add(configurations, "bpc", params)
    in [ "POST", %r{\A/v1/billing_portal/configurations/} ] then found(configurations.find { |row| row["id"] == id(path) }&.merge!(params))
    in [ "GET", "/v1/prices" ] then list(prices.select { |row| params["lookup_keys"].include?(row["lookup_key"]) })
    in [ "POST", "/v1/prices" ] then add(prices, "price", params.merge("recurring" => params["recurring"].merge("interval_count" => 1)))
    in [ "GET", %r{\A/v1/products/} ] then found(products[id(path)])
    in [ "POST", "/v1/products" ] then [ 200, products[params["id"]] = params ]
    in [ "POST", %r{\A/v1/products/} ] then found(products[id(path)]&.merge!(params))
    in [ "GET", "/v1/subscriptions" ] then list(subscriptions.values.select { |row| row["customer"] == params["customer"] && row["status"] != "canceled" })
    in [ "GET", %r{\A/v1/subscriptions/} ] then found(subscriptions[id(path)])
    end
  end

  def id(path) = path.split("/").last
  def list(rows) = [ 200, { "data" => rows } ]
  def found(row) = row ? [ 200, row ] : [ 404, { "error" => { "code" => "resource_missing", "message" => "No such object" } } ]
  def keep(store, prefix, row) = [ 200, store["#{prefix}_#{store.size + 1}"] = row.merge("id" => "#{prefix}_#{store.size + 1}") ]
  def add(rows, prefix, row) = [ 200, row.merge("id" => "#{prefix}_#{rows.size + 1}").tap { |made| rows << made } ]

  def expire(session)
    return [ 400, { "error" => { "message" => "Only open sessions can be expired" } } ] unless session["status"] == "open"

    [ 200, session.merge!("status" => "expired") ]
  end
end
