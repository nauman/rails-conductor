# The first setup of a server, as one action (see PrepareServer). Report-first:
# it ends password and root logins, so the caller sees that before agreeing.
class PrepareServerTool
  include ActorScoped

  def initialize(user:)
    @user = user
  end

  def call(input)
    server = find_server(input)
    return Result.fail("Server not found: #{input['server_id'] || input['server_name']}") unless server
    return Result.fail("#{server.name} has no SSH key or address yet.") unless server.ssh_configured?
    return Result.fail("Verify that #{server.name} is yours first, on its page.") unless server.ownership_verified?

    unless input["confirm"] == true
      note = "Caddy already serves ports 80 and 443 here, so preparing will refuse. #{PrepareServer::BEHIND_CADDY}" if server.edge_type == "caddy"
      return Result.ok(server: server.name, status: "not_started", **{ note: note }.compact,
                       will: [ "install Docker", "create the deploy user, with Docker access",
                               "turn on the firewall and harden SSH", "create the shared Docker network",
                               "start the web proxy on ports 80 and 443" ],
                       warning: PrepareServer::ACKNOWLEDGEMENT,
                       next: "Ask the person, then call again with confirm:true.")
    end
    return Result.fail("#{server.name} is already being prepared.") unless server.claim_prepare!

    PrepareServerJob.perform_later(server.id)
    Result.ok(server: server.name, status: "running",
              message: "Preparing #{server.name}; it takes a few minutes. Follow it with conductor_read " \
                       "action=server server_id=#{server.id}, under `prepare`.",
              _organization: server.organization)
  end
end
