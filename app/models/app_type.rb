# What kind of app this is, and what Conductor assumes about it until told otherwise.
#
# The database defaults are a Rails app's: a health check at /up, migrations before a
# release, deploy seeds. A Node app deployed with them fails at its first deploy, on
# `bin/rails` or on a 404. These apply when an app is created, and only to settings
# that nobody gave.
class AppType
  Type = Struct.new(:key, :label, :hint, :defaults, keyword_init: true)

  NOT_RAILS = { health_check_path: "/", migrates: false, seeds_needed: false }.freeze

  ALL = [
    Type.new(key: "rails", label: "Rails", hint: "Health check at /up, database migrations before each release.",
             defaults: { health_check_path: "/up", migrates: true, seeds_needed: true }.freeze),
    Type.new(key: "node", label: "Node.js or Next.js",
             hint: "Needs a Dockerfile. The app must listen on 0.0.0.0 and the port in PORT (3000 unless you set it).", defaults: NOT_RAILS),
    Type.new(key: "other", label: "Something else",
             hint: "Anything with a Dockerfile. It must listen on 0.0.0.0 and the port in PORT (3000 unless you set it).", defaults: NOT_RAILS)
  ].freeze

  KEYS = ALL.map(&:key).freeze

  def self.find(key) = ALL.find { |type| type.key == key.to_s }
end
