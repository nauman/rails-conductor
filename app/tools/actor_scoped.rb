# Scopes resource lookups to the acting user's organizations. Multi-tenant MCP:
# a per-user/per-org token (ApiToken) runs as that user — a non-admin — so its
# tools can only see and act on apps in organizations the user belongs to.
# Admins (the legacy shared CONDUCTOR_MCP_TOKEN runs as the first admin) keep
# global access, preserving existing single-tenant behaviour.
module ActorScoped
  # Global (all-org) scope is ONLY for the legacy shared token — an admin actor
  # with no bound organization (Current.organization is nil), or a nil actor
  # (trusted internal call). A per-user/per-org API token binds Current.organization,
  # so even an admin using an org-scoped token stays confined to that org — admin
  # status must not let an org-A token reach org-B resources.
  def actor_admin?
    return true if @user.nil?
    @user.admin? && !Current.org_scoped
  end

  # Servers this actor may touch.
  def visible_servers
    actor_admin? ? Server.all : Server.where(organization_id: actor_org_ids)
  end

  # Apps this actor may touch.
  def visible_apps
    actor_admin? ? App.all : App.where(organization_id: actor_org_ids)
  end

  # Deployments for apps this actor may touch.
  def visible_deployments
    actor_admin? ? Deployment.all : Deployment.where(app_id: visible_apps.select(:id))
  end

  # Find an app by id/name, scoped to what the actor may touch.
  def find_app(input)
    if input["app_id"].present?
      visible_apps.find_by(id: input["app_id"])
    elsif input["app_name"].present?
      visible_app_named(input["app_name"])
    end
  end

  # Two apps may have one name. The caller may go on to deploy, change or delete what
  # this returns, so it does not pick: app_id always names exactly one.
  def visible_app_named(name)
    matches = visible_apps.where(name: name).limit(2).to_a
    matches.first if matches.one?
  end

  # Find a server by id/name, scoped to what the actor may touch.
  def find_server(input)
    if input["server_id"].present?
      visible_servers.find_by(id: input["server_id"])
    elsif input["server_name"].present?
      visible_server_named(input["server_name"])
    end
  end

  # A server name is unique per organization, not per instance, so an actor who
  # sees several orgs can name two boxes at once. Every caller may go on to
  # reboot, remove or cut over what this returns: refuse to pick one. The caller
  # reports it as not found, and server_id always names exactly one.
  def visible_server_named(name)
    matches = visible_servers.where(name: name).limit(2).to_a
    matches.first if matches.one?
  end

  # SSH keys the actor may attach to a server (admins: all; else the actor's orgs).
  def visible_ssh_keys
    actor_admin? ? SshKey.all : SshKey.where(organization_id: actor_org_ids)
  end

  private

  # When a token is bound to a specific org (Current.organization), scope to it
  # alone; otherwise fall back to all of the user's orgs.
  def actor_org_ids
    return [ Current.organization.id ] if Current.organization
    # An org-less token reaches all the user's orgs — except suspended ones and
    # sign-ups that have not passed their card check.
    return [] unless @user

    # Explicit SQL: signup_source is NULL for every invited org, and a plain
    # where.not over two columns would turn that NULL into "excluded".
    @user.organizations.where.not(trust_level: "suspended")
         .where("organizations.signup_source IS DISTINCT FROM ? OR organizations.card_verified_at IS NOT NULL",
                Organization::OPEN_SIGNUP).ids
  end
end
