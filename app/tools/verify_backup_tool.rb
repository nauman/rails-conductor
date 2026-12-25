# Restore an app's latest dump into an empty Postgres now, on request. The nightly
# sweep tests one backup a night across everyone, so an app's turn can be weeks away.
class VerifyBackupTool
  include ActorScoped

  def initialize(user:)
    @user = user
  end

  def call(input)
    app = find_app(input)
    return Result.fail("App not found: #{input['app_id'] || input['app_name']}") unless app

    backup = app.backups.enabled.first || app.backups.first
    return Result.fail("#{app.name} has no backup configured") unless backup
    return Result.fail("#{app.name} has no finished backup to restore yet. Run backup_now first.") if backup.runs.verifiable.none?

    VerifyBackupRestoreJob.perform_later(backup.id, requested: true)
    Result.ok({
      app: app.name, backup_id: backup.id, started: true,
      message: "Restoring #{app.name}'s latest dump into an empty throwaway Postgres on its server. " \
               "Read restore_test in backup_config in a minute or two.",
      _organization: app.organization
    })
  end
end
