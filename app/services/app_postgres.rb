# Gives an app a Postgres of its own on its server, with nothing to register first.
#
# "Provision database" used to need a cluster: a running Postgres container that
# someone had started by hand and then described here. A new server has none, so the
# first database on it could only be made over SSH.
#
# The container belongs to this app (DedicatedDbProvisioner), publishes no port, and
# its address is derived at each deploy (App#derived_database_urls), so nobody copies
# a password. A server that already has a shared cluster keeps using that.
class AppPostgres
  def initialize(app, provisioner: nil)
    @app = app
    @provisioner = provisioner || DedicatedDbProvisioner.new(app: app)
  end

  # Why this app cannot have one, or nil.
  def refusal
    server = @app.server
    return "Choose a server for #{@app.name} first." if server.nil?
    return "#{server.name} has no SSH access yet. Finish setting it up first." unless server.ssh_configured?
    return "Verify that #{server.name} is yours first, on its page." unless server.ownership_verified?
    return "Prepare #{server.name} first, on its page." if server.offers_prepare? && server.last_prepare_at.nil?
    if @app.env_variables.exists?(key: "DATABASE_URL")
      return "#{@app.name} already has a DATABASE_URL. Remove it first, or the app would keep using that database."
    end

    @provisioner.check!
    nil
  rescue DedicatedDbProvisioner::NotDedicated
    "#{@app.name} is set to use a shared cluster, and #{server.name} has none. Register one under Databases."
  rescue DedicatedDbProvisioner::Unreachable
    "Only an app that runs in a container can reach a database Conductor makes."
  end

  # The record at once, the work in a job: the first time, the server fetches Postgres.
  def start!
    made = nil
    database = @app.with_lock do
      existing = @app.databases.order(:id).last
      next existing if existing&.active? || existing&.being_set_up?

      @provisioner.reserve!(companions: @app.rails? ? Database::RAILS_COMPANIONS : []).tap do |record|
        made = record if record.previously_new_record?
      end
    end
    # Not inside the lock: its transaction is still open there, and a worker that is
    # quick enough finds no such record and drops the job.
    AppPostgresJob.perform_later(made.id) if made
    @app.broadcast_database
    database
  end

  def finish!(database)
    @provisioner.build!(database)
    database.record_setup(status: "active")
  rescue StandardError => e
    database.record_setup(status: "error", detail: explain(e.message))
  end

  private

  def explain(message)
    return "Docker is not ready on #{@app.server.name}. Prepare the server first." if message.match?(/docker: (command )?not found|Cannot connect to the Docker daemon|permission denied.*docker/i)

    message
  end
end
