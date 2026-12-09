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
class SetRegistryCredentialTool
  include OrgResolvable

  def initialize(user:)
    @user = user
  end

  def call(input)
    username = input["username"].to_s.strip
    password = input["password"].to_s
    return Result.fail("username is required (the registry login, e.g. the Docker Hub account)") if username.blank?
    return Result.fail("password is required — pipe it in: bin/conductor set-registry <org> <username>") if password.blank?

    org, err = resolve_organization(input)
    return Result.fail(err) unless org

    server = Credential.registry_host(input["registry_server"].presence || Credential::DEFAULT_REGISTRY)
    cred = org.registry_credential_for(server) ||
           org.credentials.new(provider: Credential::REGISTRY_PROVIDER, endpoint: server)
    cred.assign_attributes(name: "Container registry (#{server})", api_key: username, api_secret: password, active: true)
    return Result.fail(cred.errors.full_messages.join(", ")) unless cred.save

    Result.ok({
      organization: org.name,
      registry_server: server,
      username: username,
      configured: true,
      overridden_by: org.apps.select { |app| app.kamal? && app.registry_override?(server) }.map(&:name),
      not_inheriting: org.apps.select { |app| app.kamal? && !app.self_describing? }.map(&:name),
      message: "Registry login for #{server} stored for #{org.name}. Self-describing kamal apps that " \
               "do not set their own KAMAL_REGISTRY_PASSWORD now use it on their next deploy; " \
               "grandfathered apps (not_inheriting) keep their own, since their registry is in their repo.",
      _organization: org
    })
  end
end
