# To the owners, who are the ones that can pay. BillingNotices decides when.
class BillingMailer < ApplicationMailer
  before_action do
    @organization = params[:organization]
    @date = params[:date]
    @billing_url = billing_url
  end

  def trial_ending = to_owners("Your Conductor trial ends on #{day(@date)}")
  def payment_failed = to_owners("Your Conductor payment did not go through")
  def locked = to_owners("Deploys are paused for #{@organization.name}")
  def backups_ending = to_owners("Backups for #{@organization.name} stop on #{day(@date)}")
  def backups_stopped = to_owners("Backups for #{@organization.name} have stopped")

  private

  def to_owners(subject)
    owners = @organization.memberships.owner.includes(:user).map { |membership| membership.user.email }
    mail(to: owners, subject: subject) if owners.any?
  end

  def day(date) = date.strftime("%-d %B %Y")
  helper_method :day
end
