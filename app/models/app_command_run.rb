# One command that somebody ran in an app's container: who, where, what, and how it
# ended. Written before the command starts, so a run that Conductor lost is on record too.
# The output is not kept, and stored secrets are hidden in the command (AppSecretMask).
class AppCommandRun < ApplicationRecord
  # unknown: the command was sent and Conductor never learned how it ended.
  STATUSES = %w[running succeeded failed timed_out no_container ambiguous not_started unknown].freeze
  MAX_PARTS = 100
  MAX_BYTES = 16 * 1024
  # No run is waited for this long, so one that is still "running" lost its Conductor process.
  LOST_AFTER = 10.minutes

  belongs_to :organization
  belongs_to :app, optional: true
  belongs_to :server, optional: true
  belongs_to :user, optional: true

  validates :app_name, presence: true
  validates :status, inclusion: { in: STATUSES }

  scope :recent, -> { order(created_at: :desc, id: :desc) }

  # Why this cannot be run, or nil. A list of texts only: a single line would need a
  # shell to take it apart, and that is what must not happen on the server.
  def self.refusal(command)
    unless command.is_a?(Array) && command.any? && command.all?(String)
      return "`command` must be a list of texts: the program, then each argument, e.g. [\"node\", \"script.js\", \"--all\"]."
    end
    return "The first part of `command` must be the program to run." if command.first.blank?
    return "`command` has more than #{MAX_PARTS} parts." if command.size > MAX_PARTS
    return "`command` is over #{MAX_BYTES} bytes." if command.sum(&:bytesize) > MAX_BYTES

    "`command` must be valid text, without null characters." unless command.all? { |part| part.valid_encoding? && part.exclude?("\0") }
  end

  def finish!(status, exit_code: nil)
    update!(status: status, exit_code: exit_code, finished_at: Time.current)
  end

  # Conductor failed along the way. That may be the database, so this must not fail too: a
  # run that stays "running" is shown as unknown after LOST_AFTER.
  def lost!
    update_columns(status: "unknown", exit_code: nil, finished_at: Time.current)
  rescue StandardError => e
    Rails.logger.error("AppCommandRun #{id} could not be marked as unknown: #{e.class}")
  end

  def outcome
    return "ended with exit #{exit_code}" if status == "failed"
    return "result unknown" if status == "running" && created_at < LOST_AFTER.ago

    { "no_container" => "no running container", "timed_out" => "stopped waiting", "ambiguous" => "not run",
      "not_started" => "not run", "unknown" => "result unknown" }.fetch(status, status)
  end

  def succeeded? = status == "succeeded"

  # For reading, not for pasting into a shell.
  def command_line = command.map { |part| part.match?(/\A[^\s"']+\z/) ? part : part.inspect }.join(" ")
end
