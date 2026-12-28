class BackupRestoreJob < ApplicationJob
  queue_as :ops

  def perform(restore_id)
    restore = BackupRestore.find_by(id: restore_id)
    return if restore.nil?

    case restore.status
    when "queued" then BackupRestorer.new(restore).run!
    when "failed" then BackupRestorer.new(restore).sweep! # BackupRestore.reap_stale
    end
  end
end
