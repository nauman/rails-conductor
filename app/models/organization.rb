class Organization < ApplicationRecord
  has_many :memberships, dependent: :destroy
  has_many :users, through: :memberships
  has_many :invitations, dependent: :destroy

  has_many :servers, dependent: :nullify
  has_many :apps, dependent: :nullify
  has_many :database_clusters, dependent: :destroy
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

  validates :name, presence: true

  # Create an org and make the given user its owner, atomically.
  #
  # The instance GitHub App grant (see GithubApp.serves?) comes with the org only
  # when a platform admin creates it — never from the sign-up mode or from params,
  # so no tenant can mint a granted org for itself, in any mode.
  def self.create_for(user, name:)
    transaction do
      org = create!(name: name, github_app_granted_at: (Time.current if user.admin?))
      org.add_member(user, role: :owner)
      org
    end
  end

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
end
