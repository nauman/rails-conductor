# A plan of the hosted service, from config/plans.yml.
class Plan
  INTERVALS = %w[month year].freeze
  attr_reader :key, :name, :servers, :people, :pitch

  class << self
    def config = @config ||= YAML.safe_load_file(Rails.root.join("config/plans.yml")).freeze
    def all = @all ||= config.fetch("plans").map { |key, attributes| new(key, attributes) }.freeze
    def find(key) = all.find { |plan| plan.key == key.to_s }
    def trial = all.first # a trial has the smallest plan's limits
    def currency = config.fetch("currency")
    def trial_days = config.fetch("trial_days").days
    def grace_days = config.fetch("grace_days").days
    def refund_days = config.fetch("refund_days").days
    def backup_days_after = config.fetch("backup_days_after").days
  end

  def initialize(key, attributes)
    @key = key
    @name, @pitch, @servers, @people = attributes.values_at("name", "for", "servers", "people")
    @amounts = attributes.slice(*INTERVALS)
  end

  # In the currency's smallest unit, as Stripe counts.
  def amount(interval) = @amounts.fetch(interval)

  # How Conductor finds the price in Stripe. The amount is part of it, so a new amount is
  # a new price and nobody is charged a number the page does not show.
  def lookup_key(interval) = "conductor_#{key}_#{interval}_#{amount(interval)}_#{self.class.currency}"

  def price(interval) = self.class.format(amount(interval))

  def self.format(amount, currency = self.currency)
    unit = { "usd" => "$", "aud" => "A$", "eur" => "€", "gbp" => "£" }.fetch(currency.to_s.downcase) { "#{currency.to_s.upcase} " }
    whole = (amount % 100).zero?
    ActiveSupport::NumberHelper.number_to_currency(amount / 100.0, unit: unit, precision: whole ? 0 : 2)
  end

  def covers_servers?(count) = servers.nil? || count <= servers
  def covers_people?(count) = people.nil? || count <= people
  def ==(other) = other.is_a?(Plan) && other.key == key
end
