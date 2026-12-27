require "json"
require "shellwords"

# A server whose only program is Caddy's admin API, as CaddyClient calls it over SSH. It
# keeps the config, so a test can ask where a hostname ends up and not which calls were made.
class FakeCaddyHost
  attr_reader :config, :loads, :commands, :error
  # :refuse — nothing changes. :lose_reply — it changes, and the caller hears an error.
  # :go_blank — it changes, and from then on every answer is empty, but not an error.
  attr_accessor :on_load, :readable

  def initialize(routes = {})
    @loads = 0
    @commands = []
    @readable = true
    @config = { "apps" => { "http" => { "servers" => { "srv0" => { "listen" => [ ":443" ],
      "routes" => routes.map { |domain, upstream| route(domain, upstream) } } } } } }
  end

  def upstreams
    config.dig("apps", "http", "servers").values.flat_map { |server| server["routes"] }.to_h do |route|
      [ route.dig("match", 0, "host", 0), route.dig("handle", 0, "upstreams", 0, "dial") ]
    end
  end

  def execute_with_status(command)
    @commands << command
    words = Shellwords.split(command)
    return { success: true, output: "" } unless words.first == "curl"
    return answer(true) if words.include?("GET") && @blank
    return answer(readable, JSON.generate(config)) if words.include?("GET")

    @loads += 1
    return answer(false) if on_load == :refuse

    @config = JSON.parse(words.last)
    @readable = false if on_load == :go_dark
    @blank = on_load == :go_blank
    answer(on_load.nil?)
  end

  private

  def answer(ok, body = "")
    @error = ok ? nil : "connection lost"
    { success: ok, output: body, stdout: body, stderr: @error.to_s }
  end

  def route(domain, upstream)
    slug = domain.start_with?("*.") ? "wildcard-#{domain[2..]}" : domain
    { "@id" => "conductor-route-#{slug.tr('.', '-')}", "match" => [ { "host" => [ domain ] } ],
      "handle" => [ { "handler" => "reverse_proxy", "upstreams" => [ { "dial" => upstream } ] } ] }
  end
end
