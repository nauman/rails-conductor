class Database < ApplicationRecord
  include OrganizationConsistency
  validate_same_organization :database_cluster, :app

  STATUSES = %w[pending active error].freeze

  # What a new Rails app keeps beside its main database. Each is <name>_<suffix>,
  # owned by the same role, and reaches the app as <SUFFIX>_DATABASE_URL, which
  # Rails reads for the database of that name in config/database.yml. An app that
  # does not name one there never opens it.
  RAILS_COMPANIONS = %w[cache queue cable].freeze
  # Longer than fetching the Postgres image and starting it takes.
  SETUP_STALE = 15.minutes

  belongs_to :organization
  belongs_to :database_cluster
  belongs_to :app, optional: true

  encrypts :password

  validates :name, :username, presence: true
  validates :status, inclusion: { in: STATUSES }
  validate { errors.add(:companions, "are not known") if (Array(companions) - RAILS_COMPANIONS).any? }

  def active? = status == "active"
  def being_set_up? = status == "pending" && updated_at > SETUP_STALE.ago
  def companion_names = companions.map { |suffix| companion_name(suffix) }

  # Postgres cuts a name off at 63 bytes without an error, and then the cache and the
  # cable of an app with a long name are one database.
  def companion_name(suffix) = "#{name.byteslice(0, MAX_NAME - suffix.bytesize - 1)}_#{suffix}"
  MAX_NAME = 63

  # Connection URL for the app's deploy config. Host is the cluster's container
  # name (reachable on the shared docker network).
  # The host is the cluster's ASSIGNED alias, not its container name (ADR 0011).
  # A container name is a display value an operator can retype; this URL is
  # re-derived on every deploy, so a rename used to break the next one silently.
  # The app's deploy network is what it will resolve the host FROM, so the alias
  # only counts if it was observed there. Falls back to the app's own network, and
  # to no constraint when there is no app — in which case connect_host answers with
  # whatever it has, which is the conservative container name until an alias exists.
  def database_url(network: app&.deploy_network, name: self.name)
    host = database_cluster.connect_host(network: network)
    "postgres://#{username}:#{password}@#{host}:#{database_cluster.port}/#{name}"
  end

  # Every address the app needs, by the name of its environment variable.
  def urls(network: app&.deploy_network)
    companions.each_with_object("DATABASE_URL" => database_url(network: network)) do |suffix, all|
      all["#{suffix.upcase}_DATABASE_URL"] = database_url(network: network, name: companion_name(suffix))
    end
  end

  # For a database on a shared cluster, whose address is not derived at deploy. One
  # the app already has stays: it may point at data that is somewhere else.
  def set_urls_on_app!
    return [] if app.nil? || app.env_variables.exists?(key: "DATABASE_URL")

    added = urls.reject { |key, _| app.env_variables.exists?(key: key) }
    added.each { |key, value| app.env_variables.create!(key: key, value: value, secret: true) }
    if added.key?("QUEUE_DATABASE_URL") && app.runs_its_own_jobs?
      app.env_variables.create!(key: App::RUN_JOBS_KEY, value: "true")
    end
    added.keys
  end

  def record_setup(status:, detail: nil)
    update!(status: status, detail: detail&.truncate(255))
    app&.broadcast_database
  end
end
