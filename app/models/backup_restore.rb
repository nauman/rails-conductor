# One attempt to bring a dump back into the app's own database (BackupRestorer).
#
# The database it replaces is kept beside the new one, so "undo" is a switch back. It is
# removed only when somebody asks: after two restores of the wrong dumps in a row, the
# first copy kept is the only one with the data.
class BackupRestore < ApplicationRecord
  STATUSES = %w[queued running completed failed undone].freeze
  ACTIVE = %w[queued running].freeze
  # Longer than any one step takes. Past it, the process that ran it is gone.
  STALE_AFTER = 12.hours
  # These are over in seconds, and hold up the app's backups while they last.
  QUICK_STEPS = { switching: "switching databases", deleting: "deleting the kept copy" }.freeze
  QUICK_STALE_AFTER = 15.minutes

  belongs_to :organization
  belongs_to :app
  belongs_to :backup
  belongs_to :backup_run
  belongs_to :database
  belongs_to :user, optional: true

  validates :status, inclusion: { in: STATUSES }

  scope :active, -> { where(status: ACTIVE) }
  scope :recent, -> { order(id: :desc) }

  after_commit -> { broadcast_refresh_to backup }, on: [ :create, :update ]

  def self.reap_stale
    quick = where(step: QUICK_STEPS.values, updated_at: ..QUICK_STALE_AFTER.ago)
    active.merge(where(updated_at: ..STALE_AFTER.ago).or(quick)).find_each do |restore|
      restore.update!(status: "failed", finished_at: Time.current,
                      detail: "Conductor was interrupted while it was #{restore.step || 'waiting'}. The switch to the restored " \
                              "database happens all at once or not at all, so the app has one of the two. Check its data.")
      BackupRestoreJob.perform_later(restore.id) # clears what it left on the server
    end
  end

  def active? = ACTIVE.include?(status)
  def at_step(text) = update!(status: "running", step: text)
  def finish(status, detail = nil, **attrs) = update!(status: status, detail: detail, step: nil, finished_at: Time.current, **attrs)

  # Databases this attempt makes. Postgres cuts a name at 63 bytes without a word.
  def incoming_name = "#{database.name.first(40)}_restore_#{id}"

  # What the one in use will be called once it is replaced. Switching back and forth
  # alternates between two names, because the kept copy still has the other.
  #
  # The name says which of the two is in use: "before" is what the restore replaced.
  def status_with(kept) = kept == kept_names.first ? "completed" : "undone"
  def aside_name = (kept_names - [ previous_database ]).first
  def kept_names = %w[before after].map { |word| "#{database.name.first(40)}_#{word}_#{id}" }

  # Which copy is kept now. Not by its name alone: after a few switches the same name holds
  # other data.
  def kept_copy = "#{previous_database} #{finished_at&.utc&.iso8601(6)}"

  def switchable? = previous_database.present? && !active?
end
