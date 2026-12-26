# The emails about money, each sent once to the owners. What is due follows from where the
# organization stands, so it does not matter whether a webhook or the daily sweep notices.
class BillingNotices
  TRIAL_WARNING = 3.days
  BACKUP_WARNING = 7.days

  def initialize(organization, now: Time.current)
    @organization = organization
    @now = now
    @standing = Billing::Standing.new(organization, now: now)
  end

  def deliver_due
    return if @standing.exempt? || @organization.suspended?

    due.each do |kind, date|
      key = "#{kind}:#{date.to_date}"
      next unless claim(key)

      BillingMailer.with(organization: @organization, date: date).public_send(kind).deliver_later
    end
  end

  private

  def due
    ends = @standing.ends_at
    case @standing.state
    when :trial then ends && ends <= @now + TRIAL_WARNING ? { trial_ending: ends } : {}
    when :grace then { payment_failed: ends }
    when :locked then locked(ends)
    else {}
    end
  end

  def locked(ends)
    backups_end = @standing.backups_end_at
    return { backups_stopped: backups_end } if @standing.backups_stopped?
    return { locked: ends, backups_ending: backups_end } if backups_end <= @now + BACKUP_WARNING

    { locked: ends }
  end

  # Under a lock, because a webhook and the sweep can look at the same moment.
  def claim(key)
    @organization.with_lock do
      next false if @organization.billing_notices.key?(key)

      @organization.update!(billing_notices: @organization.billing_notices.merge(key => @now.iso8601))
    end
  end
end
