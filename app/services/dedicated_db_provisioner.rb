# App-transfer spec 26, Slice 2. Materializes the dedicated-container DB model
# for an app: stands up `<app>-db` (Postgres container + volume + network),
# registers it as a DatabaseCluster, and provisions the app's database on it.
# The result is a self-contained, portable unit — the whole point of the
# dedicated model (Decision A). Idempotent: safe to re-run.
#
# Placement (Decision A): `colocated` puts the container on the app's own server;
# `dedicated_host` targets a separate DB server passed as `server:`. The default
# is colocated on the app's server.
class DedicatedDbProvisioner
  class NotDedicated < StandardError; end
  class NoServer < StandardError; end
  class Unreachable < StandardError; end

  def initialize(app:, server: nil, container_client: nil, sql_client: nil, image: PostgresContainerClient::DEFAULT_IMAGE)
    @app = app
    @server = server || app.server
    @container_client = container_client
    @sql_client = sql_client
    @image = image
  end

  def provision!
    check!

    cluster = ensure_cluster!
    ensure_container!(cluster)
    existing = cluster.databases.find_by(app: @app)
    return existing if existing&.status == "active"

    # A non-active record is a prior failed/pending attempt — discard it so a
    # retry reconciles instead of piling up duplicate Database rows.
    existing&.destroy
    # Both, explicitly: provision_database! defaults the username to the name, which
    # would have created the role `<base>` owning a database also called `<base>` —
    # not the `<base>_production` every other path expects.
    cluster.provision_database!(name: @app.database_name(server: @server),
                                username: @app.database_username(server: @server),
                                app: @app, client: @sql_client,
                                # The databases beside it move with it: without them the app
                                # would start on the new server with nowhere to put its queue.
                                companions: @app.provisioned_database&.companions || [])
  end

  # The same in two halves, for a caller that shows progress: the record at once, then
  # the slow part (fetching the image, starting Postgres) from a job.
  def reserve!(companions: [])
    check!

    cluster = ensure_cluster!
    existing = cluster.databases.find_by(app: @app)
    return existing if existing&.active?

    existing&.destroy
    cluster.databases.create!(organization: @app.organization, app: @app, companions: companions,
                              name: @app.database_name(server: @server),
                              username: @app.database_username(server: @server),
                              password: SecureRandom.hex(24), status: "pending")
  end

  def build!(database)
    cluster = database.database_cluster
    ensure_container!(cluster)
    (@sql_client || PostgresClusterClient.new(cluster)).create_database(
      name: database.name, username: database.username, password: database.password,
      companions: database.companion_names, adopt: true
    )
    database
  end

  def check!
    raise NotDedicated, "app #{@app.slug} is not in dedicated database_mode" unless @app.dedicated_db?
    raise NoServer, "no target server for #{@app.slug}'s dedicated DB" unless @server
    ensure_reachable!
  end

  private

  # A colocated dedicated DB is reachable only if the app shares a Docker network
  # with it. Refuse the cases we can't yet make reachable rather than provision an
  # island: dedicated_host (a bridge network can't span boxes — needs a routable
  # endpoint) and native apps (a host process joins no Docker network).
  def ensure_reachable!
    unless @app.colocated_db?
      raise Unreachable, "#{@app.slug}: dedicated_host placement needs a cross-box routable endpoint — not wired yet; use colocated"
    end
    unless @app.deploy_network
      raise Unreachable, "#{@app.slug}: reachability for #{@app.deploy_method} apps isn't wired yet — only apps in containers share a network with their DB"
    end
  end

  # Persist the cluster (with its admin password) FIRST, then ensure the
  # container exists using that persisted password. This makes retries safe: a
  # crash after the container is created but before the row is saved can't happen
  # (row is saved first), and re-running reuses the same password rather than
  # generating a new one the running container would reject.
  def ensure_cluster!
    @app.organization.database_clusters.find_or_create_by!(
      server: @server, container_name: @app.dedicated_db_container_name
    ) do |c|
      c.name = @app.dedicated_db_container_name
      # DECLARE IT. Conductor assigned this container's name, so the cluster never
      # needs the alias — but only if that fact is recorded rather than inferred
      # from how the name happens to look or from who its tenants happen to be.
      c.kind = "dedicated"
      c.admin_username = ADMIN_USERNAME
      c.admin_password = SecureRandom.hex(24)
      c.port = 5432
    end
  end

  def ensure_container!(cluster)
    container_client.create!(
      container_name: @app.dedicated_db_container_name,
      volume: @app.dedicated_db_volume,
      network: @app.deploy_network,
      admin_username: cluster.admin_username,
      admin_password: cluster.admin_password,
      image: @image
    )
  end

  ADMIN_USERNAME = "conductor".freeze

  def container_client
    @container_client ||= PostgresContainerClient.new(@server)
  end
end
