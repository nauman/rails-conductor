class Organization < ApplicationRecord
  has_many :memberships, dependent: :destroy
  has_many :users, through: :memberships
  has_many :invitations, dependent: :destroy
  has_one :subscription, dependent: :destroy

  has_many :servers, dependent: :nullify
  has_many :apps, dependent: :nullify
  has_many :database_clusters, dependent: :destroy
  has_many :backup_restores, dependent: :delete_all
  has_many :databases, dependent: :destroy
  has_many :cron_jobs, dependent: :destroy
  has_many :credentials, dependent: :nullify

  # GitHub API token (a fine-grained PAT or App installation token) for managing
  # deploy keys / webhooks on this org's repos.
  def github_token
    credentials.active.for_provider("github").first&.api_key
  end
  # The registry login this org's kamal apps share for `server`, unless an app
  # carries its own (App#inherited_registry_pairs). One per registry server.
  def registry_credential_for(server)
    host = Credential.registry_host(server)
    credentials.active.for_provider(Credential::REGISTRY_PROVIDER).order(:id)
               .detect { |cred| Credential.registry_host(cred.endpoint.presence || Credential::DEFAULT_REGISTRY) == host }
  end

  has_many :backups, dependent: :nullify
  has_many :ssh_keys, dependent: :nullify
  has_many :database_pulls, dependent: :nullify
  has_many :scripts, dependent: :destroy

  has_many :abuse_flags, dependent: :destroy
  has_many :trust_events, dependent: :destroy

  validates :name, presence: true

  # ---- Trust (plan 02 § 5.3) -------------------------------------------------
  #
  #   new       — a self-signed-up tenant inside its first period: limited powers.
  #   trusted   — every invited org, and a sign-up promoted after a clean period.
  #   suspended — an admin stopped it: tokens revoked, jobs halted, no operations.
  #
  # The column default is `trusted`, so every org that existed before open sign-up
  # keeps exactly the powers it had. Only the sign-up path writes `new`.
  TRUST_LEVELS = %w[new trusted suspended].freeze
  OPEN_SIGNUP = "open_signup".freeze

  # How an org came to be here (`signup_source`). NULL is the operator's own: the
  # operator's team, and everyone invited before customers existed.
  #
  #   open_signup — a stranger signed up.
  #   customer    — the operator invited an outside customer. `trusted`, so its
  #                 owner has full control of its own servers and no new-account
  #                 limits, but it is still not us: nothing of theirs runs on
  #                 Conductor's host, addresses stay guarded and servers prove
  #                 control.
  CUSTOMER = "customer".freeze
  OUTSIDE_SOURCES = [ OPEN_SIGNUP, CUSTOMER ].freeze
  PROMOTION_PERIOD = 7.days

  validates :trust_level, inclusion: { in: TRUST_LEVELS }

  def new_tenant? = trust_level == "new"
  def trusted? = trust_level == "trusted"
  def suspended? = trust_level == "suspended"
  def self_signed_up? = signup_source == OPEN_SIGNUP
  def customer? = signup_source == CUSTOMER
  def outside_tenant? = OUTSIDE_SOURCES.include?(signup_source)

  # The operator's own orgs, as SQL. Spelled with IS NULL because NOT IN drops NULLs.
  scope :operator_vetted, lambda {
    where(trust_level: "trusted")
      .where("organizations.signup_source IS NULL OR organizations.signup_source NOT IN (?)", OUTSIDE_SOURCES)
  }
  def card_verified? = card_verified_at.present?

  # Does anything this org asks for run ON the control plane — a build on the
  # Conductor host, or a Kamal process parsing the org's repo there (deploy.yml
  # is ERB, .kamal/secrets is shell, .kamal/hooks are executables)? Each of those
  # is code from the tenant running beside every other tenant's secrets.
  #
  # Only the operator's own orgs get it: never a self-signed-up or customer org,
  # whatever its trust level (§ 5.3 "operator org only"), and never a new/suspended one.
  def control_plane_execution_allowed?
    trusted? && !outside_tenant?
  end

  # Servers of an org the operator did not vet must prove control before any job
  # runs on them, and connect only to public addresses (§ 5.4).
  def untrusted_network_origin?
    outside_tenant? || !trusted?
  end

  # A new org cannot reach onboarding (or anything else) before the card check.
  def card_check_required?
    self_signed_up? && !card_verified?
  end

  # May this org act through a token or OAuth grant (API, MCP) at all? Same gate
  # as the web: not suspended, and past the card check.
  def tenant_access_refusal
    return "This organization is suspended." if suspended?
    return "Finish the card check in the browser before using the API or MCP." if card_check_required?

    nil
  end

  def change_trust!(to, reason:, by: nil)
    to = to.to_s
    raise ArgumentError, "unknown trust level #{to}" unless TRUST_LEVELS.include?(to)
    return if trust_level == to

    transaction do
      trust_events.create!(from_level: trust_level, to_level: to, reason: reason, user: by)
      update!(trust_level: to)
    end
  end

  # Kill switch for one tenant: stop it acting and revoke everything that lets
  # it act without a browser session. Scheduled work stops at the SSH boundary:
  # SshConnection refuses every server of a suspended org, so backups, metrics,
  # deploys and audits all fail closed without each job knowing about trust.
  def suspend!(by:, reason: "admin")
    transaction do
      change_trust!("suspended", reason: reason, by: by)
      ApiToken.where(organization_id: id).delete_all
      Doorkeeper::AccessToken.where(organization_id: id, revoked_at: nil).update_all(revoked_at: Time.current)
      Doorkeeper::AccessGrant.where(organization_id: id, revoked_at: nil).update_all(revoked_at: Time.current)
    end
  end

  # The day a new org becomes trusted by itself, or nil when it will not: no card
  # check yet, or something in the window that stops #promotable?.
  def promotion_date
    return nil unless new_tenant? && card_verified?

    due = card_verified_at + PROMOTION_PERIOD
    due if promotable?(now: [ due, Time.current ].max)
  end

  # Option B (decision 2, 2026-11-21): promote a new org 7 days after its card
  # check if the window is clean — no abuse flags, no suspension.
  def promotable?(now: Time.current)
    return false unless new_tenant? && card_verified?
    return false if card_verified_at > now - PROMOTION_PERIOD
    return false if abuse_flags.where(created_at: card_verified_at..).exists?
    return false if trust_events.where(to_level: "suspended").exists?

    true
  end

  # One flag per kind per hour: a scheduled job hitting the same refusal every
  # two minutes is one event, not thirty rows.
  def flag_abuse!(kind, detail = nil)
    return if abuse_flags.where(kind: kind.to_s, created_at: 1.hour.ago..).exists?

    abuse_flags.create!(kind: kind.to_s, detail: detail.to_s.first(500))
  end

  # Create an org and make the given user its owner, atomically.
  #
  # The instance GitHub App grant (see GithubApp.serves?) comes with the org only
  # when a platform admin creates it — never from the sign-up mode or from params,
  # so no tenant can mint a granted org for itself, in any mode.
  # stranger: nothing says who this is, so an outsider unless we know better.
  def self.create_for(user, name:, stranger: false)
    transaction do
      org = create!(name: name, github_app_granted_at: (Time.current if user.admin?),
                    **trust_for_new_org(user, stranger: stranger))
      org.add_member(user, role: :owner)
      org
    end
  end

  # Who vets an org created from inside the app (the "new organization" page)?
  # In invite-only mode the operator's own people get a trusted org, as before.
  # In open mode a non-admin's extra org is a sign-up in all but name: it starts
  # new, is marked self-signed-up, and passes its own card check — otherwise a
  # second org would be a way round every limit the first one has.
  #
  # Closing sign-up does not vet anyone, and an invitation is only as good as who
  # sent it: a person known here only through outside orgs gets an outside org.
  def self.trust_for_new_org(user, stranger: false)
    return {} if user.admin?
    return { trust_level: "new", signup_source: OPEN_SIGNUP } if SignupMode.open?

    case user.outside_source || (CUSTOMER if stranger && user.organizations.operator_vetted.none?)
    when OPEN_SIGNUP then { trust_level: "new", signup_source: OPEN_SIGNUP }
    when CUSTOMER    then { signup_source: CUSTOMER }
    else {}
    end
  end

  # A new org for an outside customer. The admin who creates it does not join it;
  # the customer's owner comes in by invitation and starts at guided setup.
  def self.create_customer!(name:, owner_email:, by:)
    transaction do
      org = create!(name: name, signup_source: CUSTOMER)
      org.trust_events.create!(from_level: org.trust_level, to_level: org.trust_level,
                               reason: "created as a customer", user: by)
      invitation = org.invitations.create!(email: owner_email.to_s.downcase.strip, role: "owner", invited_by: by)
      [ org, invitation ]
    end
  end

  class SourceChangeRefused < StandardError; end

  # Treat an existing invited org as an outside customer from now on. Its servers
  # must prove control before Conductor connects again. Nothing on its apps is
  # rewritten — a build venue is only read by KamalDeployer, which refuses them
  # first — so undoing this restores exactly what was there.
  def treat_as_customer!(by:)
    with_lock do
      raise SourceChangeRefused, "#{name} is already an outside organization." if outside_tenant?
      if users.where(admin: true).exists? || apps.self_managed.exists?
        raise SourceChangeRefused, "#{name} has a platform admin in it, or runs Conductor itself — it is not a customer."
      end
      # The refusal to run here is asked when a deploy starts, so one that already
      # started must finish first.
      if Deployment.in_progress.where(app: apps).exists?
        raise SourceChangeRefused, "#{name} has a deploy in progress. Try again when it has finished."
      end
      if (borrowed = borrowed_records).any?
        raise SourceChangeRefused, "#{name} uses things that are not its own: #{borrowed.first(5).to_sentence}" \
                                   "#{" and #{borrowed.size - 5} more" if borrowed.size > 5}. Give it its own first."
      end

      # An admin does not join an organization we do not vouch for (Invitation).
      invitations.pending.where(email: User.admins.select(:email)).destroy_all
      change_source!(CUSTOMER, reason: "marked as a customer", by: by)
    end
  end

  # What its records use of the operator's, or of another organization. An outside
  # organization may not: with the operator's SSH key it would reach the operator's servers.
  def borrowed_records
    [ Server, App, Backup, DatabaseCluster, Database, CronJob ].flat_map do |model|
      model.where(organization_id: id).flat_map do |record|
        record.borrowed.map { |used| "#{model.model_name.human.downcase} #{record.try(:name) || record.id} (#{used})" }
      end
    end
  end

  # Undo of the above, for an org that turned out to be ours.
  def treat_as_team!(by:)
    with_lock do
      raise SourceChangeRefused, "#{name} is not a customer organization." unless customer?
      # Nobody would look at its subscription any more, and Stripe would go on charging.
      if subscription&.live? && subscription.cancel_at.nil?
        raise SourceChangeRefused, "#{name} pays for a subscription. Cancel it in Stripe first."
      end

      change_source!(nil, reason: "marked as the operator's team", by: by)
    end
  end

  def change_source!(source, reason:, by:)
    trust_events.create!(from_level: trust_level, to_level: trust_level, reason: reason, user: by)
    update!(signup_source: source)
  end
  private :change_source!

  def add_member(user, role: :member)
    memberships.create!(user: user, role: role)
  end

  def owner?(user)
    memberships.exists?(user: user, role: :owner)
  end

  # Owner or editor — may run ordinary infrastructure operations here. Asked
  # through OperatorPolicy rather than directly; see that class for the bands.
  def operator?(user)
    memberships.exists?(user: user, role: [ :owner, :editor ])
  end

  def role_for(user)
    memberships.find_by(user: user)&.role
  end

  def onboarded?
    onboarded_at.present?
  end

  # Made with somebody's account, and nothing was ever done in it, nor by an admin about it:
  # what is known of an abuser stays. One with a card on file is somebody.
  def never_used?
    !onboarded? && !suspended? && stripe_customer_id.blank? && memberships.one? &&
      [ invitations, servers, apps, database_clusters, credentials, ssh_keys, scripts, backups, trust_events, abuse_flags ].all?(&:none?)
  end
end
