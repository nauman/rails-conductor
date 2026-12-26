class Server < ApplicationRecord
  # Generated on demand rather than at creation: a server only needs one when it
  # actually fronts on-demand TLS, and a token that exists for every server is a
  # secret with no purpose sitting in every row.
  def ask_token!
    return ask_token if ask_token.present?

    update!(ask_token: SecureRandom.urlsafe_base64(24))
    ask_token
  end

  PROVIDERS = %w[hetzner digitalocean linode vultr aws gcp azure].freeze
  STATUSES = %w[online degraded offline rebooting].freeze

  # The identity every app-level operation uses. Root is provisioning-only and
  # must be asked for explicitly (see #ssh_user_or_default).
  DEFAULT_SSH_USER = "deploy".freeze

  # How long after a Conductor-initiated reboot we treat the box being unreachable
  # as expected (status stays "rebooting", no offline alert) rather than an outage.
  REBOOT_GRACE = 8.minutes
  OFFLINE_FAILURE_THRESHOLD = 2

  belongs_to :organization, optional: true
  belongs_to :ssh_key, optional: true
  has_many :apps, dependent: :nullify
  has_many :backups, dependent: :nullify
  has_many :script_runs, dependent: :destroy
  has_many :database_pulls, dependent: :destroy
  has_many :cron_jobs, dependent: :destroy

  # Unique per organization, not per instance: a global rule let one tenant learn
  # another's server names by collision (plan 02 § 6 item 2). A name is a display
  # identity; nothing on the control plane is keyed by it.
  validates :name, presence: true, uniqueness: { scope: :organization_id }
  validate :within_tenant_server_limit, on: :create
  validate :address_is_public_for_unvetted_org, if: -> { will_save_change_to_ip_address? || will_save_change_to_organization_id? }

  # Early feedback only. The binding check is SshConnection#connect_address,
  # which re-resolves on every connect (DNS rebinding).
  def address_is_public_for_unvetted_org
    return unless organization&.untrusted_network_origin? && ip_address.present?

    EgressGuard.resolve!(ip_address, organization: organization)
  rescue EgressGuard::Refused => e
    errors.add(:ip_address, "cannot be used: #{e.message}")
  end
  validates :status, inclusion: { in: STATUSES }
  validates :provider, inclusion: { in: PROVIDERS }, allow_blank: true
  # Defense in depth against cross-tenant key assignment: an attached key must
  # belong to the same org as the server (skipped for legacy null-org records).
  validate :ssh_key_matches_organization

  def borrowed = (ssh_key && ssh_key.organization_id != organization_id ? [ "SSH key #{ssh_key.name}" ] : [])

  def ssh_key_matches_organization
    return if ssh_key.nil? || organization_id.nil?
    # A legacy org-less key is the operator's. An org it did not vet never gets one.
    return if ssh_key.organization_id.nil? && !organization&.untrusted_network_origin?
    return if ssh_key.organization_id == organization_id

    errors.add(:ssh_key, "must belong to the same organization as the server")
  end

  def within_tenant_server_limit
    return unless organization && TenantLimits.server_limit_reached?(organization)

    errors.add(:base, "New organizations can register up to #{TenantLimits.limit(organization, :servers)} servers")
  end

  # Proof of control (§ 5.4). Servers of orgs the operator vetted never needed it.
  def ownership_verified?
    return true unless organization&.untrusted_network_origin?

    ownership_verified_at.present?
  end

  # The proof was about one address. Point the server somewhere else and it has to
  # be made again, or a proven server would be a way to any address at all.
  before_update :forget_ownership_proof, if: -> { (ip_address_changed? || ssh_port_changed?) && !ownership_verified_at_changed? }

  def forget_ownership_proof
    self.ownership_verified_at = nil
    # Written even if it was nil when this copy was loaded: the proof may have come in
    # since, and it was about the old address.
    ownership_verified_at_will_change!
  end

  scope :online, -> { where(status: "online") }
  scope :degraded, -> { where(status: "degraded") }
  scope :offline, -> { where(status: "offline") }
  scope :recently_seen, -> { where("last_seen_at > ?", 5.minutes.ago) }
  scope :with_ssh, -> { where.not(ssh_key_id: nil).where.not(ip_address: [ nil, "" ]) }

  # Package installs run async; push the result panel to the server page live.
  # Live fleet (spec 08): metrics arrive from a background job, so the dashboard has
  # to be told — otherwise the numbers are only ever as fresh as the last page load,
  # which is exactly what makes people trust `htop` over the control plane.
  after_update_commit :broadcast_dashboard_card, if: :saved_change_to_metrics_updated_at?
  after_update_commit :broadcast_package_install, if: :saved_change_to_last_package_install_at?

  # Persist a ServerAudit rollup so the deploy preflight can read posture without a
  # live SSH probe. Called after any audit run (UI/SSH).
  # `findings` are the audit's checks; only the ones that did not pass are kept,
  # because they are what a preflight warning has to name.
  def record_audit!(status, findings: [])
    kept = Array(findings).select { |c| %i[warn fail].include?(c.status&.to_sym) }
                          .map { |c| { "key" => c.key.to_s, "label" => c.label, "status" => c.status.to_s, "detail" => c.detail } }
    update_columns(last_audit_status: status.to_s, last_audit_at: Time.current, last_audit_findings: kept)
  end

  def audit_fresh?(within: 7.days) = last_audit_at.present? && last_audit_at > within.ago

  # Store the outcome of a post-reboot recovery pass (RebootRecoveryJob) so the
  # UI/MCP can show what recovery verified + remediated. Internal bookkeeping —
  # skip callbacks/validation like record_audit!.
  def record_recovery!(report)
    update_columns(last_recovery_report: report.to_s, last_recovery_at: Time.current)
  end

  # Honest status for display. A server Conductor has never actually reached
  # (no successful metrics/health check → last_seen_at is nil) reads "pending",
  # not the "online" default stored at registration. Prevents never-connected
  # servers from looking healthy.
  def display_status
    last_seen_at.present? ? status : "pending"
  end

  def ever_seen? = last_seen_at.present?

  def package_install_running? = last_package_install_status == "running"

  def broadcast_dashboard_card
    return unless organization

    broadcast_replace_to(
      organization, :dashboard,
      target: ActionView::RecordIdentifier.dom_id(self, :dashboard_card),
      partial: "dashboard/server_card", locals: { server: self }
    )
  end

  def broadcast_package_install
    broadcast_replace_to(
      self,
      target:  ActionView::RecordIdentifier.dom_id(self, :package_install),
      partial: "servers/package_install",
      locals:  { server: self }
    )
  end

  # "Prepare this server" runs async; its panel follows each step.
  after_update_commit :broadcast_prepare, if: :saved_change_to_last_prepare_log?

  # A run that has said nothing for this long is dead: its worker went away.
  PREPARE_STALE = 45.minutes

  def prepare_running?
    last_prepare_status == "running" && last_prepare_at.present? && last_prepare_at > PREPARE_STALE.ago
  end

  def prepared? = last_prepare_status == "succeeded"
  def prepare_steps = Array(last_prepare_log&.dig("steps"))
  def prepare_error = last_prepare_log&.dig("error")

  # Offered on a proven server with no web edge yet, and on one it was run on before.
  def offers_prepare?
    ssh_configured? && ownership_verified? && (last_prepare_at.present? || !edge_type.in?(%w[caddy kamal_proxy]))
  end

  # Take the one slot, atomically: two runs at once would install over each other.
  def claim_prepare!
    claimed = self.class.where(id: id)
                  .where("last_prepare_status IS DISTINCT FROM 'running' OR last_prepare_at IS NULL OR last_prepare_at < ?", PREPARE_STALE.ago)
                  .update_all(last_prepare_status: "running", last_prepare_at: Time.current, last_prepare_log: nil)
    reload
    claimed == 1
  end

  def broadcast_prepare
    broadcast_replace_to(
      self,
      target:  ActionView::RecordIdentifier.dom_id(self, :prepare),
      partial: "servers/prepare",
      locals:  { server: self }
    )
  end

  # OS updates run async too; push the result panel live.
  after_update_commit :broadcast_system_update, if: :saved_change_to_last_update_at?

  def update_running? = last_update_status == "running"

  def broadcast_system_update
    broadcast_replace_to(
      self,
      target:  ActionView::RecordIdentifier.dom_id(self, :system_update),
      partial: "servers/system_update",
      locals:  { server: self }
    )
  end

  def formatted_memory
    return "0 / 0 GB" if memory_total_mb.to_i.zero?
    "#{(memory_used_mb.to_f / 1024).round(1)} / #{(memory_total_mb.to_f / 1024).round} GB"
  end

  def formatted_uptime
    return "—" if uptime_seconds.to_i.zero?

    seconds = uptime_seconds.to_i
    days = (seconds / 86400).to_i
    hours = ((seconds % 86400) / 3600).to_i

    days > 0 ? "#{days}d #{hours}h" : "#{hours}h"
  end

  def cpu_display
    "#{cpu_percent}%"
  end

  def disk_display
    "#{disk_percent}%"
  end

  def ssh_configured?
    ssh_key.present? && ip_address.present?
  end

  # Root is for provisioning only — every app-level operation runs as the deploy
  # user, because root-run commands leave root:root files the container and the
  # deploy user can never write or chown back, and that surfaces at the NEXT
  # deploy. HardenServer asks for root explicitly (the deploy user does not exist
  # yet on a fresh box), so nothing needs an implicit root fallback here.
  def ssh_user_or_default
    ssh_user.presence || DEFAULT_SSH_USER
  end

  def ssh_port_or_default
    ssh_port.presence || 22
  end

  def caddy_admin_port
    caddy_port.presence || 2019
  end

  EDGE_LABELS = { "caddy" => "Caddy", "kamal_proxy" => "kamal-proxy", "other" => "Other", "none" => "None" }.freeze

  # Human label for the detected web edge (what routes :80/:443 on this box).
  def edge_label
    EDGE_LABELS[edge_type] || "Unknown"
  end

  def edge_detected?
    edge_type.present? && edge_type != "unknown"
  end

  def metrics_fresh?
    metrics_updated_at.present? && metrics_updated_at > 5.minutes.ago
  end

  def metrics_stale?
    ssh_configured? && !metrics_fresh?
  end

  # Samples and inventory are different kinds of fact.
  #
  # Utilisation, load, memory-in-use and disk% are SAMPLES — each probe replaces
  # the last. Core count is INVENTORY: it changes only when the machine does, and
  # a probe that failed to read it must not erase what we already knew. Letting a
  # sample overwrite inventory is how a 6-core box comes to report 1.
  def update_metrics!(metrics)
    attrs = {
      cpu_percent: metrics[:cpu_percent],
      memory_used_mb: metrics[:memory_used_mb],
      memory_total_mb: metrics[:memory_total_mb],
      disk_percent: metrics[:disk_percent],
      uptime_seconds: metrics[:uptime_seconds],
      load_average: metrics[:load_average],
      status: "online",
      last_seen_at: Time.current,
      metrics_updated_at: Time.current,
      metrics_failure_count: 0,
      rebooting_at: nil # the box answered — the reboot window is over
    }
    # Only when this probe actually read it. Absent = unknown = leave it alone.
    attrs[:cpu_cores] = metrics[:cpu_cores] if metrics[:cpu_cores].present?

    update!(attrs)
  end

  # A Conductor-initiated reboot is in flight: show a transitional state and open
  # the grace window so the expected unreachability isn't mistaken for an outage.
  def mark_rebooting!
    update!(status: "rebooting", rebooting_at: Time.current)
  end

  # Within the grace window after a reboot we issued — being unreachable is expected.
  def rebooting_grace? = rebooting_at.present? && rebooting_at > REBOOT_GRACE.ago

  # One failed poll is degraded reachability, not proof that the host is down.
  # The next successful metrics sample resets status to online; only a second
  # consecutive failed polling cycle crosses the offline/notification boundary.
  def record_metrics_failure!
    return if rebooting_grace?

    with_lock do
      return if status == "offline"

      failure_count = metrics_failure_count + 1
      update!(metrics_failure_count: failure_count, status: "degraded")
      mark_offline! if failure_count >= OFFLINE_FAILURE_THRESHOLD
    end
  end

  def mark_offline!
    # Don't flip an intentional reboot to "offline" (or alert) while it's still
    # within the expected-down grace window — that's a false alarm.
    return if rebooting_grace?

    was_online = status != "offline"
    update!(status: "offline", last_seen_at: Time.current)

    # Send notification only if transitioning to offline
    AlertMailer.server_offline(self).deliver_later if was_online
  end
end
