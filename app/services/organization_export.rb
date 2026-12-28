# What an organization has in Conductor, as data it can take along. Names of secrets, never
# their values: the file is likely to end up in a download folder.
class OrganizationExport
  def initialize(organization)
    @organization = organization
  end

  def to_h
    {
      exported_at: Time.current.iso8601,
      organization: @organization.slice(:name, :created_at),
      members: @organization.memberships.includes(:user).map { |membership| { email: membership.user.email, role: membership.role } },
      servers: @organization.servers.order(:id).map { |server| server.slice(:name, :ip_address, :ssh_user, :ssh_port, :created_at) },
      apps: @organization.apps.includes(:server).order(:id).map { |app| app_row(app) },
      databases: @organization.databases.includes(:database_cluster).order(:id).map { |database|
        database.slice(:name, :username).merge(container: database.database_cluster&.container_name)
      },
      backups: @organization.backups.includes(:app, :credential).order(:id).map { |backup| backup_row(backup) },
      scheduled_jobs: @organization.cron_jobs.includes(:server).order(:id).map { |job| job.slice(:name, :cron_expression).merge(command: without_logins(job.command), server: job.server.name) },
      stored_credentials: @organization.credentials.order(:id).map { |credential| credential.slice(:name, :provider) },
      ssh_keys: @organization.ssh_keys.order(:id).map { |key| key.slice(:name, :public_key) }
    }
  end

  private

  # https://name:token@host is a secret in the middle of something that is none. It ends
  # before the first "/", "?" or "#": an "@" after that is part of the address. Up to the
  # last "@" before that, whatever is in between: a password can have any of it, and rather a
  # changed command than a piece of a password.
  def without_logins(text) = text&.gsub(%r{(\w+://)[^/?#\s"]+@}, '\1')

  def app_row(app)
    app.slice(:name, :source_image, :volumes, :memory_limit, :cpu_limit, :pids_limit, :branch, :deploy_method, :app_type, :domain, :health_check_path)
       .merge(repository_url: without_logins(app.repository_url), server: app.server&.name, setting_names: app.env_variables.order(:key).pluck(:key),
              last_deployed_commit: app.deployments.successful.order(:id).last&.commit_sha)
  end

  def backup_row(backup)
    backup.slice(:provider, :bucket_name, :schedule, :retention_days, :enabled)
          .merge(app: backup.app&.name, files: backup.runs.where(status: "completed").where.not(object_key: nil).order(:id).pluck(:object_key))
  end
end
