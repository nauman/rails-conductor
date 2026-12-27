class BackupJob < ApplicationJob
  queue_as :default

  # run_id is optional so jobs already enqueued under the previous signature
  # still execute after a deploy; DatabaseBackup opens its own run when it is
  # missing, so history is recorded either way.
  def perform(backup_id, run_id = nil)
    backup = Backup.find(backup_id)
    # It was asked for before the restore began. Later is soon enough: a restore that lost
    # its process stops counting after a while (BackupRestore.reap_stale).
    return later(backup_id, run_id) if backup.being_restored?

    run = run_id && BackupRun.find_by(id: run_id)
    attempt = DatabaseBackup.new(backup, run: run, may_wait: true)
    attempt.run!
    later(backup_id, attempt.run.id) if attempt.postponed?
  end

  private

  def later(*) = self.class.set(wait: 2.minutes).perform_later(*)
end
