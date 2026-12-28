class BackupsController < ApplicationController
  include OperatorOnly
  owner_only :destroy, :destroy
  before_action :set_backup, only: [:show, :edit, :update, :destroy, :run, :verify]

  def index
    @backups = current_organization.backups.includes(:server, :app, :credential).order(created_at: :desc)
    @storage_ready = @backups.any?(&:storage_keys?) || BackupDefaults.storage_credentials(current_organization).any?(&:verified?)
    # Coverage leads the page: the fleet had 0 of 12 apps protected and the old list
    # couldn't show that, because an app with no backup has no row.
    @unprotected_apps = current_organization.apps.naggable.includes(:backups).reject { |app| app.backups.any? }
  end

  def show
  end

  def new
    # On, and for as long as "Protect it nightly" keeps them: the page calls that the default.
    @backup = current_organization.backups.new(enabled: true, retention_days: BackupDefaults::RETENTION_DAYS)
    load_form_data
  end

  def edit
    load_form_data
  end

  def create
    @backup = current_organization.backups.new(backup_params)

    if @backup.save
      redirect_to @backup, notice: "Backup configuration created."
    else
      load_form_data
      render :new, status: :unprocessable_entity
    end
  end

  def update
    if @backup.update(backup_params)
      redirect_to @backup, notice: "Backup configuration updated."
    else
      load_form_data
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @backup.destroy
    redirect_to backups_path, notice: "Backup deleted."
  end

  # Protect every app that should be protected, with defaults the operator can change
  # afterwards. Skips apps that already have a backup, and apps the operator has parked —
  # acting on a placeholder is the same mistake as nagging about one.
  def protect_all
    unless BackupDefaults.storage_credentials(current_organization).any?(&:verified?)
      return redirect_to new_storage_connection_path, alert: "Backups need somewhere to go first. Choose a storage service."
    end

    protected_now = current_organization.apps.naggable.reject { |app| app.backups.any? }
                                        .filter_map { |app| BackupDefaults.new(app).protect! }

    notice = if protected_now.any?
      "Protected #{helpers.pluralize(protected_now.size, 'app')} — nightly, keep 14 days. Change any of it below."
    else
      "Nothing to protect: every app that should have a backup already has one."
    end

    redirect_to backups_path, notice: notice
  end

  # Create the R2 bucket a backup is about to write to, without leaving Conductor.
  def create_bucket
    name = (params[:bucket_name] || params.dig(:backup, :bucket_name)).to_s.strip
    r = R2Bucket.new(current_organization.credentials.where(provider: "cloudflare")).create!(name: name)

    redirect_back fallback_location: backups_path,
                  notice: (r.message if r.ok?), alert: (r.message unless r.ok?)
  end

  def run
    return redirect_to @backup, alert: Backup::RESTORING if @backup.being_restored?

    run = @backup.record_dispatch!(trigger: "manual")
    BackupJob.perform_later(@backup.id, run.id)
    redirect_to @backup, notice: "Backup started. Check back for status."
  end

  # Restore the latest dump into an empty Postgres now, instead of waiting for a night
  # when this backup's turn comes.
  def verify
    if @backup.runs.verifiable.none?
      return redirect_to @backup, alert: "There is no finished backup to restore yet. Run it first."
    end

    VerifyBackupRestoreJob.perform_later(@backup.id, requested: true)
    redirect_to @backup, notice: "Restoring the latest dump into an empty Postgres. The result shows here in a minute or two."
  end

  private

  def set_backup
    @backup = current_organization.backups.find(params[:id])
  end

  def load_form_data
    @servers = current_organization.servers.order(:name)
    @apps = current_organization.apps.order(:name)
    @credentials = BackupDefaults.storage_credentials(current_organization).select do |cred|
      !cred.object_storage? || cred.verified? || cred == @backup.credential
    end
    # Also one that is switched off or has no keys: without it in the list, the form would
    # show another one, and saving anything would move the backup there.
    @credentials |= current_organization.credentials.where(id: @backup.credential_id_was).to_a
    @r2_account = current_organization.credentials.exists?(provider: "cloudflare")
  end

  def backup_params
    params.require(:backup).permit(
      :server_id, :app_id, :credential_id, :provider, :bucket_name,
      :retention_days, :status, :enabled, :schedule, :env_file
    )
  end
end
