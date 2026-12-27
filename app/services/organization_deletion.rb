# Removes an organization and everything Conductor keeps about it, in one transaction.
#
# Rows are deleted directly, without callbacks: nothing here may reach out to a server, a
# DNS zone or a bucket. What runs on the customer's servers is theirs and stays.
class OrganizationDeletion
  class Refused < StandardError; end

  STILL_CHARGED = "Cancel the subscription on the Billing page first, so that you are not charged again.".freeze

  def self.refusal(organization)
    return STILL_CHARGED if organization.subscription&.live? && organization.subscription.cancel_at.nil?
    return "Conductor itself runs from this organization." if organization.apps.where(self_managed: true).exists?
    return "A deploy is running. Wait for it to finish." if Deployment.in_progress.where(app_id: organization.apps.select(:id)).exists?
    return "A backup is being brought back. Wait for it to finish." if BackupRestore.active.exists?(organization: organization)
    return "A backup is being made. Wait for it to finish." if organization.backups.any?(&:being_made?)

    nil
  end

  def initialize(organization)
    @organization = organization
  end

  # `by` also loses their account when this was their only organization and they ask for it.
  def call(by:, account: false)
    ActiveRecord::Base.transaction do
      @organization.lock!
      problem = self.class.refusal(@organization)
      raise Refused, problem if problem

      delete_rows
      delete_account(by) if account && !by.admin? && by.memberships.none?
    end
    Rails.logger.info("[organization] #{@organization.id} deleted by its owner")
  end

  private

  # Children before parents. The foreign keys check this list: a table it forgets, or a row
  # of another organization that points here, stops the whole thing. A test covers every
  # table that has an organization_id.
  def delete_rows
    apps = App.where(organization_id: @organization.id)
    servers = Server.where(organization_id: @organization.id)
    backups = Backup.where(organization_id: @organization.id)

    owned(BackupRestore, AppTransfer, Decommission, StorageBucket, DatabasePull, CronJob, Database, DatabaseCluster)
    BackupRun.where(backup_id: backups.select(:id)).delete_all
    backups.delete_all

    Jazari::Runbook.where(runbookable_type: "App", runbookable_id: apps.select(:id)).delete_all
    Jazari::Run.where(subject_type: "App", subject_id: apps.select(:id)).delete_all
    [ SeedApplication, SiteCheck, DeployChecklistItem, DeployKey, EnvVariable, InfraRevision, Deployment ].each do |model|
      model.where(app_id: apps.select(:id)).delete_all
    end
    apps.delete_all

    ScriptRun.where(server_id: servers.select(:id)).delete_all
    ScriptRun.where(script_id: Script.where(organization_id: @organization.id).select(:id)).delete_all
    owned(Script)
    servers.delete_all
    owned(SshKey, Credential, Invitation, TrustEvent, AbuseFlag, McpCall, ApiToken, Doorkeeper::AccessGrant, Doorkeeper::AccessToken,
          Subscription, Membership)
    BillingEvent.where(customer: @organization.stripe_customer_id).delete_all if @organization.stripe_customer_id
    @organization.delete
  end

  def owned(*models) = models.each { |model| model.where(organization_id: @organization.id).delete_all }

  def delete_account(user)
    Doorkeeper::AccessGrant.where(resource_owner_id: user.id).delete_all
    Doorkeeper::AccessToken.where(resource_owner_id: user.id).delete_all
    Passwordless::Session.where(authenticatable: user).delete_all
    SignupIntent.where(email_digest: SignupIntent.email_digest(user.email)).delete_all
    [ Deployment, DatabasePull, InfraRevision, McpCall, TrustEvent, ScriptRun, SiteCheck, SeedApplication ].each do |model|
      model.where(user_id: user.id).update_all(user_id: nil) if model.column_names.include?("user_id")
    end
    user.destroy!
  end
end
