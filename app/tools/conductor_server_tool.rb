# Consolidated server tool: flat `action` enum delegating via EnumDispatch.
class ConductorServerTool
  include EnumDispatch

  ACTIONS = {
    "register"        => RegisterServerTool,
    "update"          => UpdateServerTool,
    "add_ssh_key"     => GenerateSshKeyTool,
    "test_connection" => TestServerConnectionTool,
    "audit"           => ServerAuditTool,
    "apply_updates"   => ApplyServerUpdatesTool,
    "install_packages" => InstallServerPackagesTool,
    "run_script"      => RunScriptTool,
    "prepare"         => PrepareServerTool,
    "harden"          => HardenServerTool,
    "repair_identity" => RepairServerIdentityTool,
    "reboot"          => RebootServerTool,
    "reclaim_swap"    => ReclaimSwapTool,
    "net_diagnose"    => NetDiagnoseTool,
    "unban_cloudflare" => UnbanCloudflareTool,
    "proxy_inspect"   => KamalProxyTools::Inspect,
    "proxy_update"    => KamalProxyTools::Update,
    "proxy_update_status" => KamalProxyTools::Status,
    "remove"          => RemoveServerTool
  }.freeze

  DEFINITION = {
    name: "conductor_server",
    description: "Server management. IDENTITY RULE: Conductor operates every host as the " \
      "**deploy** user (the default when ssh_user is unset). Root is for provisioning and " \
      "hardening ONLY, and must be requested explicitly — never register or update a server " \
      "with ssh_user 'root' to get unblocked on an app-level task. Root-run commands leave " \
      "root:root files the container and the deploy user can never write or chown back, and " \
      "the breakage surfaces at the NEXT deploy, far from the command that caused it. If " \
      "deploy cannot do something, fix the provisioning (use action=harden, or the docker " \
      "group / ownership / a scoped sudo rule). Set `action` to one of: " \
      "register (add a host to the fleet — name, ip_address, ssh_user; optional ssh_key_id, provider), " \
      "update (change an existing host — server_id/server_name + any of name, ip_address, ssh_user, ssh_port, provider, region, build_role, and attach an SSH key via ssh_key_id or ssh_key_name), " \
      "add_ssh_key (generate a deploy keypair on the Conductor server — optional name; private key stays in Conductor. You should NOT need to install the public half by hand: registration installs it, and repair_identity installs it on a server that predates that), " \
      "repair_identity (install Conductor's own key in a server's authorized_keys and prove it authenticates — for servers registered before Conductor did this itself; runs as the ordinary SSH user, never root), " \
      "test_connection (verify Conductor can SSH to a host and refresh its metrics — server_id/server_name; run this after attaching a key), " \
      "audit (read-only security/patch posture — server_id/server_name; firewall, SSH hardening, DB exposure, pending updates), " \
      "apply_updates (apply OS updates — server_id/server_name + scope security|all; with scope:all it REBOOTS when a kernel update leaves reboot-required, unless reboot:false — DISRUPTIVE, confirm first), " \
      "reboot (reboot a server now — server_id/server_name; via the vetted wrapper, scheduled so it returns cleanly. Use to activate a pending kernel. DISRUPTIVE — confirm), " \
      "reclaim_swap (force swapped-out pages back into RAM and bring swap up empty — server_id/server_name. Use when swap reads high while RAM is free: Linux never pages swap back in on its own, so that is a record of PAST pressure, and a box with swap already full has no headroom for the next spike. Runs a root-owned wrapper that REFUSES unless free RAM is 2x what is in swap, because swapoff with nowhere to put the pages OOM-kills a live box. Non-disruptive when it runs. ASYNC: enqueues a job and returns immediately — read the outcome from conductor_read action=server (`swap_reclaim`), and never re-issue while it says running, because a second swapoff over the first can shed a device), " \
      "net_diagnose (READ-ONLY host network state — server_id/server_name. fail2ban jails and every currently banned address, ufw rules, the edge container, conntrack count/max, and listen-queue overflows/drops. Flags any ban inside Cloudflare's published ranges, which is the question a 522 investigation ends on: a banned Cloudflare edge drops a SUBSET of connections, so the site flickers through the proxy while the origin answers directly every time. Changes nothing. If the ranges cannot be fetched it says UNKNOWN rather than reporting no Cloudflare bans — those look identical and mean opposite things), " \
      "unban_cloudflare (release fail2ban bans inside Cloudflare's ranges and add those ranges to ignoreip — server_id/server_name. REPORT-FIRST: a bare call lists what it would unban and changes nothing; confirm:true acts. The root-owned wrapper derives Cloudflare's ranges ITSELF and takes no arguments, so only Cloudflare addresses can be released no matter what the caller asks for, and it unbans nothing if it cannot verify the range list. ignoreip is RUNTIME state — add the ranges to jail.local to survive a fail2ban restart), " \
      "proxy_inspect (READ-ONLY look at the server's kamal-proxy — server_id/server_name: running image, ports, volumes, networks, run command and options, and the routes it holds now. Environment values and secret-looking flags are never printed. Says whether Conductor can reproduce the container for an update), " \
      "proxy_update (replace the server's kamal-proxy with a named image version — server_id/server_name + version e.g. v0.10.5. REPORT-FIRST: a bare call prints the plan and changes nothing; confirm:true starts it. Runs ON THE HOST by itself, so it finishes even though the caller's connection drops when the proxy stops (Conductor may sit behind it): pulls first and stops nothing if the pull or a run-command check fails; keeps the same config volume, ports, networks and options, so routes and certificates carry over; checks every route and every host that answered before, and goes back to the old container by itself if they do not return. Optional idle_timeout (seconds) sets --idle-timeout on the new container only. DISRUPTIVE — about a second of interruption for every public host on the box; owner only. Returns a run_id), " \
      "proxy_update_status (the outcome of a proxy_update — server_id/server_name + optional run_id, default the latest: phase, result succeeded|refused|failed_before_stop|rolled_back|rollback_failed, measured outage, and the host log. Read it after proxy_update; urgent:true means public hosts may be down), " \
      "install_packages (install OS packages — server_id/server_name + packages), " \
      "run_script (run a provisioning/deploy script on a server — server_id, script_name e.g. server-provision, ruby-install, app-setup), " \
      "prepare (FIRST SETUP of a new server — server_id/server_name. From a bare Ubuntu or Debian box Conductor can reach as root: installs Docker, creates the deploy user with Docker access, hardens SSH and the firewall, creates the network apps share and starts the web proxy on ports 80 and 443. Run it once after registering a server and before its first deploy. REPORT-FIRST: a bare call says what will change; confirm:true starts it. It turns OFF password and root logins, so ask the person first. Refuses, changing nothing, when something else already uses port 80 or 443. ASYNC: follow it with conductor_read action=server (`prepare`). Safe to repeat), " \
      "harden (Hatchbox-style provision & harden — server_id/server_name; from root access Conductor creates a deploy+sudo user, enables ufw + fail2ban, disables SSH root/password login, closes an exposed host Postgres, and switches to managing the box as deploy. Never self-locks (root surrendered only after a live deploy+sudo check); idempotent. Turns an at-risk box green), " \
      "remove (deregister a server — server_id/server_name; refuses if apps are still attached unless force:true. Destructive — confirm).",
    input_schema: {
      type: "object",
      properties: {
        action:            { type: "string", enum: %w[register update add_ssh_key test_connection audit apply_updates install_packages run_script prepare harden repair_identity reboot reclaim_swap net_diagnose unban_cloudflare proxy_inspect proxy_update proxy_update_status remove], description: "Which server operation" },
        confirm:           { type: "boolean", description: "prepare / unban_cloudflare / proxy_update: required to act. Without it the call REPORTS what it would do and changes nothing." },
        version:           { type: "string",  description: "proxy_update: the kamal-proxy image tag to run, e.g. v0.10.5 (same repository as the running image)" },
        idle_timeout:      { type: "integer", minimum: 30, maximum: 3600, description: "proxy_update (optional): seconds kamal-proxy keeps an idle keep-alive connection open, set on the NEW container only (--idle-timeout). Use 905 behind Cloudflare, which reuses idle origin connections for up to 900 s. The new image must accept it before anything stops; going back starts the old container unchanged." },
        run_id:            { type: "string",  description: "proxy_update_status: the run_id proxy_update returned (default: the latest run)" },
        force:             { type: "boolean", description: "remove: deregister even if apps are still attached (detaches them)" },
        scope:             { type: "string", enum: %w[security all], description: "apply_updates: which updates (default security)" },
        reboot:            { type: "boolean", description: "apply_updates: reboot after applying when reboot-required (default true for scope:all, false for security)" },
        packages:          { type: "string", description: "install_packages: space/comma-separated package names" },
        name:              { type: "string",  description: "register: unique server name; update: rename; add_ssh_key: key name" },
        ip_address:        { type: "string",  description: "register/update: public IP or hostname" },
        ssh_user:          { type: "string",  description: "register/update: SSH login user (e.g. root, deploy)" },
        ssh_port:          { type: "integer", description: "update: SSH port (default 22)" },
        ssh_key_id:        { type: "integer", description: "register/update: SshKey id to attach for auth" },
        ssh_key_name:      { type: "string",  description: "update: attach an SshKey by name (alternative to ssh_key_id)" },
        provider:          { type: "string",  description: "register/update: hetzner, digitalocean, linode, vultr, aws, gcp, azure" },
        region:            { type: "string",  description: "update: region label" },
        build_role:        { type: "boolean", description: "update: opt this host in as a BUILD box. BuildPlacement prefers a build_role server (quietest one first) over building on a machine that serves traffic. Set it on a box you keep for quiet work, not on one fronting production." },
        server_id:         { type: "integer", description: "update/test_connection/run_script: target server id" },
        server_name:       { type: "string",  description: "update/test_connection: target server by name" },
        organization_slug: { type: "string",  description: "register: org slug (defaults to actor's first org)" },
        organization_id:   { type: "integer", description: "register: org id (overrides slug)" },
        script_name:       { type: "string",  description: "run_script: script name to run" }
      },
      required: %w[action]
    }
  }.freeze
end
