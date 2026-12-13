# Store ONE container-registry login for an organization, used by every kamal app in
# it that does not carry its own KAMAL_REGISTRY_PASSWORD (App#inherited_registry_pairs).
#
# Before this, every app held its own copy of the same registry token. When that
# token expired every copy broke at once, and the fix meant setting the same secret
# once per app. One credential per registry server means one rotation.
#
# The password must not be typed into a tool call: it would enter the transcript.
# Pipe it in with `bin/conductor set-registry <org> <username> [--server <host>]`,
# which reads it from stdin and sends it in the TLS request body.
#
# Or adopt it: `adopt_from_app` copies an app's stored KAMAL_REGISTRY_PASSWORD (and its
# KAMAL_REGISTRY_USERNAME) into the organization's credential, entirely inside
# Conductor. The secret is read from the encrypted env variable and written to the
# encrypted credential; it never appears in the tool input, the reply, a log line or
# the McpCall audit record. No person has to hold the token to make it org-wide.
class SetRegistryCredentialTool
  include OrgResolvable
  include ActorScoped

  def initialize(user:)
    @user = user
  end

  def call(input)
    return adopt(input) if input["adopt_from_app"].present?

    username = input["username"].to_s.strip
    password = input["password"].to_s
    return Result.fail("username is required (the registry login, e.g. the Docker Hub account)") if username.blank?
    return Result.fail("password is required — pipe it in: bin/conductor set-registry <org> <username>, " \
                       "or pass adopt_from_app to copy an app's stored login") if password.blank?

    org, err = resolve_organization(input)
    return Result.fail(err) unless org

    server = Credential.registry_host(input["registry_server"].presence || Credential::DEFAULT_REGISTRY)
    store(org, server, username, password)
  end

  private

  # Copy an app's stored registry login into its organization's credential. The
  # password moves from one encrypted column to another and is never returned.
  def adopt(input)
    return Result.fail("pass either password or adopt_from_app, not both") if input["password"].present?

    source, org, err = adoption_source(input)
    return Result.fail(err) if err

    env = source.env_hash
    password = env["KAMAL_REGISTRY_PASSWORD"].to_s
    return Result.fail("#{source.name} has no KAMAL_REGISTRY_PASSWORD of its own to adopt") if password.blank?

    username = env["KAMAL_REGISTRY_USERNAME"].to_s.strip
    given = input["username"].to_s.strip
    if username.present? && given.present? && given != username
      return Result.fail("#{source.name} logs in as a different user than the username given; its token belongs to its own user")
    end
    username = given if username.blank?
    return Result.fail("#{source.name} has no KAMAL_REGISTRY_USERNAME; pass username") if username.blank?

    server = Credential.registry_host(source.registry_server)
    if input["registry_server"].present? && Credential.registry_host(input["registry_server"]) != server
      return Result.fail("#{source.name}'s login is for #{server}, not #{Credential.registry_host(input['registry_server'])}")
    end

    store(org, server, username, password, adopted_from: source.name)
  end

  # [source_app, organization, error]. The source must be an app the actor may see,
  # and in the organization being configured: one org's token never becomes another's.
  def adoption_source(input)
    ref = input["adopt_from_app"].to_s.strip
    key = ref.match?(/\A\d+\z/) ? "app_id" : "app_name"
    source = find_app(key => ref)

    if input["organization_id"].present? || input["organization_slug"].present?
      org, err = resolve_organization(input)
      return [ nil, nil, err ] unless org
      return [ nil, nil, "App #{ref} is not in organization #{org.name}" ] unless source && source.organization_id == org.id
    else
      return [ nil, nil, "App not found: #{ref}" ] unless source
      org = source.organization
      return [ nil, nil, "App #{ref} has no organization" ] unless org
      return [ nil, nil, "Not authorized for that organization" ] unless org_allowed?(org)
    end

    [ source, org, nil ]
  end

  def store(org, server, username, password, adopted_from: nil)
    cred = org.registry_credential_for(server) ||
           org.credentials.new(provider: Credential::REGISTRY_PROVIDER, endpoint: server)
    cred.assign_attributes(name: "Container registry (#{server})", api_key: username, api_secret: password, active: true)
    return Result.fail(cred.errors.full_messages.join(", ")) unless cred.save

    Result.ok({
      organization: org.name,
      adopted_from: adopted_from,
      registry_server: server,
      username: username,
      configured: true,
      overridden_by: org.apps.select { |app| app.kamal? && app.registry_override?(server) }.map(&:name),
      not_inheriting: org.apps.select { |app| app.kamal? && !app.self_describing? }.map(&:name),
      message: "Registry login for #{server} stored for #{org.name}. Self-describing kamal apps that " \
               "do not set their own KAMAL_REGISTRY_PASSWORD now use it on their next deploy; " \
               "grandfathered apps (not_inheriting) keep their own, since their registry is in their repo.",
      _organization: org
    }.compact)
  end
end
