# Whether this instance charges for itself, and where an organization stands.
#
# Off unless both Stripe keys are set, so a self-hosted install never meets any of it.
module Billing
  module_function

  def enabled? = ENV["STRIPE_SECRET_KEY"].present? && ENV["STRIPE_WEBHOOK_SECRET"].present?

  # The operator's own organizations never pay.
  def applies_to?(organization) = enabled? && organization.outside_tenant?

  # One conversation with Stripe about an organization at a time: what is read there is
  # written here before anybody reads again, and two checkouts never open side by side.
  LOCK_WAIT = 30
  def lock(organization, &) = EdgeLock.hold_billing(organization, wait: LOCK_WAIT, &)

  def standing(organization) = Standing.new(organization)

  # Once, for whoever is new here: a sign-up when its card is checked, and an invited
  # customer when somebody has joined.
  def start_trial!(organization, now: Time.current)
    return if organization.trial_ends_at || !applies_to?(organization) || organization.card_check_required?
    return if organization.memberships.none?

    organization.update!(trial_ends_at: now + Plan.trial_days)
  end

  # Leaves out the backups of organizations whose scheduled backups have stopped
  # (Standing#backups_end_at has passed).
  def with_backups(backups)
    return backups unless enabled?

    stopped = Organization.where(signup_source: Organization::OUTSIDE_SOURCES).includes(:subscription)
                          .select { |organization| standing(organization).backups_stopped? }
    # By id, because "organization not in" would also drop the backups that have none.
    backups.where.not(id: Backup.where(organization_id: stopped).select(:id))
  end

  # One answer for every surface that asks what an organization may do.
  #
  #   exempt        no billing here: the operator's own, or a self-hosted install
  #   complimentary the operator gave it a plan
  #   active        paid
  #   grace         a payment failed; everything works until `ends_at`
  #   trial         everything works until `ends_at`
  #   locked        read-only since `ends_at`: no deploys, new servers or new apps
  class Standing
    attr_reader :state, :plan, :ends_at, :organization

    def initialize(organization, now: Time.current)
      @organization = organization
      @subscription = organization.subscription
      @now = now
      @state, @plan, @ends_at = work_out
    end

    %i[exempt complimentary active grace trial locked].each { |name| define_method(:"#{name}?") { state == name } }

    def server_limit = plan&.servers
    def people_limit = plan&.people

    def backups_end_at = (ends_at + Plan.backup_days_after if locked?)
    def backups_stopped? = locked? && backups_end_at <= @now

    # What to say to somebody who tried something a locked organization cannot do.
    def refusal
      return unless locked?

      "#{organization.name} has no active plan. Choose one on the Billing page to go on. Running apps are not affected."
    end

    private

    def work_out
      return [ :exempt ] unless Billing.applies_to?(organization)
      return [ :complimentary, given_plan, organization.complimentary_until&.end_of_day ] if given_plan
      return [ :active, paid_plan, @subscription.current_period_end ] if @subscription&.paid?

      grace_end = @subscription&.past_due_since && (@subscription.past_due_since + Plan.grace_days)
      return [ :grace, paid_plan, grace_end ] if grace_end&.after?(@now)
      # Not started yet counts as not used up: billing was just switched on, or nobody has joined.
      return [ :trial, Plan.trial, organization.trial_ends_at ] if organization.trial_ends_at.nil? && (@subscription.nil? || @subscription.never_started?)
      return [ :trial, Plan.trial, organization.trial_ends_at ] if organization.trial_ends_at&.after?(@now)

      [ :locked, paid_plan, [ grace_end, @subscription&.ended_at, organization.trial_ends_at, given_plan_end ].compact.max || @now ]
    end

    def given_plan
      return if organization.complimentary_until&.before?(@now.to_date)

      Plan.find(organization.complimentary_plan)
    end

    def given_plan_end = (organization.complimentary_until&.end_of_day if organization.complimentary_plan)

    # A subscription to a plan this file no longer lists gets the largest: never punish a
    # paying customer for our edit.
    def paid_plan = @subscription ? (@subscription.plan_record || Plan.all.last) : Plan.trial
  end
end
