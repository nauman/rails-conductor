# Consolidated app lifecycle tool: one flat `action` enum delegating via
# EnumDispatch to the single-purpose implementation classes.
class ConductorAppTool
  include EnumDispatch

  ACTIONS = {
    "create"      => CreateAppTool,
    "update"      => UpdateAppTool,
    "deploy"      => DeployAppTool,
    "readiness"   => AppReadinessTool,
    "rollback"    => RollbackAppTool,
    "sync_status" => SyncAppStatusTool,
    "cancel"      => CancelDeploymentAppTool,
    "convert_database" => ConvertDatabaseAppTool,
    "transfer_plan" => TransferPlanAppTool,
    "transfer"      => TransferAppTool,
    "retire"        => RetireAppTool,
    "runner"        => RunAppRunnerTool,
    "edge"          => EdgeAppTool,
    "private_http"  => PrivateHttpAppTool
  }.freeze

  DEFINITION = {
    name: "conductor_app",
    description: "App lifecycle. Set `action` to one of: " \
      "create (new app — needs name, repository_url, deploy_method; app_type rails|node|other sets fitting defaults; optional server, domain, port, branch, app_root, notes, health_check_path, dockerfile_path, migrates, migrate_command), " \
      "update (change an existing app's config — app_id/app_name + any of deploy_method, repository_url, branch, app_root, domain, port, notes, migrate_command, migrates, seeds_needed, build_venue, app_type, health_check_path, dockerfile_path), " \
      "deploy (deploy an app to the latest commit on origin/<branch> — the REMOTE, not any local checkout; PUSH FIRST, unpushed commits are not shipped. app_id/app_name; the result reports ships_from + a verify pointer and records the resolved commit_sha. Runs a preflight that BLOCKS on an at-risk server audit, a deploy hold, or a failed seed run, returning status 'blocked' with the blockers — pass force:true to override. NB: the migration row is a capability label — whether a post-deploy migrate gate exists — NOT a pending-migration/drift probe, so it never blocks), " \
      "rollback (Kamal only: boot a previously-shipped release again — app_id/app_name + optional deployment_id; omit deployment_id to roll back to the release before the current one. No rebuild — reboots the prior image Kamal retains on the host), " \
      "sync_status (check live container status over SSH — app_id/app_name), " \
      "cancel (reap a stuck in-progress deployment so the app can deploy again — deployment_id, or app_id/app_name for its latest; marks it cancelled, doesn't touch the container), " \
      "convert_database (convert a shared-cluster app to a dedicated colocated DB IN PLACE so it can be transferred — app_id/app_name; requires confirm:true, a bare call previews. REVERSIBLE until redeploy: the shared DB is left intact and the old DSN kept as DATABASE_URL_PRE_CONVERT. credential_id/bucket optional — derived from the app's own R2 config), " \
      "transfer_plan (READ-ONLY dry-run of moving an app to another server — app_id/app_name + target_server_id/target_server_name; emits the staged change set + warnings, mutates nothing), " \
      "transfer (EXECUTE a move/clone to another server — app + target_server + mode + credential_id/bucket for the DB copy; requires confirm:true, a bare call returns the plan and does nothing), " \
      "retire (DECOMMISSION an app FROM a box — app_id/app_name + from_server_id/from_server_name (named EXPLICITLY, never defaulted). DISCOVERY-FIRST: a bare call SSH-inspects the box and returns what actually holds the app's port/containers/dedicated-DB (a native puma vs docker, stale idle containers, records still homed here) and mutates NOTHING; confirm:true then stops+removes the app's OWN service-labeled containers, its dedicated DB container+volume, and the stale Conductor records for THAT box, recording an audit trail + folding learnings into the runbook. Refuses to retire the app's live home (move it first) and NEVER drops a shared-cluster DB), " \
      "runner (run a one-off command inside the app's LIVE container over SSH: app_id/app_name + ONE of `command` (any program in any app, as a list: [\"node\", \"script.js\", \"--all\"]; no shell unless you name one, e.g. [\"sh\", \"-c\", \"...\"], where the app's own settings are available as $NAME, so never type a secret), `ruby` (arbitrary Ruby via `rails runner`) or `task` (a bare rails/rake task like db:migrate:status). kamal + docker apps only. Runs real code against production — anything that writes is destructive, confirm first). OWNER-ONLY for `command` and `ruby`; a bare READ-ONLY `task` from the allowlist (#{ReadOnlyRailsTasks.to_sentence}) is available to editors too. " \
      "edge (operate the app's edge through Conductor's stable DSL — operation is reconcile, redeploy, maintenance, or live; app_id/app_name; maintenance may include message; every operation requires confirm:true. Caddy apps stay on Caddy and Kamal-proxy apps stay on Kamal. OWNER-ONLY), " \
      "private_http (call a PRIVATE docker app — no domain, loopback-only port — from its own server, so a client with Conductor access reaches it with no SSH key or public port: app_id/app_name + path (plain path, optional ?query), optional method GET|POST (default GET), body (any JSON value, sent as JSON, POST only, max 64 KB) and timeout seconds (default 12, max 15). Returns status + body (first 64 KB; truncated flags more). It sends the request the app receives, so a POST to a mutating endpoint mutates), " \
      "deploy, rollback, transfer, and a mutating runner are destructive/outward-facing — confirm with the user first.",
    input_schema: {
      type: "object",
      properties: {
        action:            { type: "string", enum: %w[create update deploy readiness rollback sync_status cancel convert_database transfer_plan transfer retire runner edge private_http], description: "Which app operation" },
        target_server_id:   { type: "integer", description: "transfer_plan/transfer: destination server by id (or target_server_name)" },
        target_server_name: { type: "string",  description: "transfer_plan/transfer: destination server by name (or target_server_id)" },
        from_server_id:     { type: "integer", description: "retire: the box to retire the app FROM, by id (or from_server_name). Named explicitly — never defaulted." },
        from_server_name:   { type: "string",  description: "retire: the box to retire the app FROM, by name (or from_server_id). Named explicitly — never defaulted." },
        mode:              { type: "string",  enum: %w[transfer clone stage], description: "transfer: 'transfer' (move + cut over + drain source), 'clone' (cut over, source stays live), or 'stage' (copy + deploy + publish, STOP before DNS so you can verify the target first). Default transfer." },
        confirm:           { type: "boolean", description: "transfer/retire: required to execute. Without it, returns the dry-run plan (transfer) or the discovery report (retire) and does NOTHING." },
        credential_id:     { type: "integer", description: "transfer (confirm): object-store (R2/S3) credential id used to copy the database" },
        bucket:            { type: "string",  description: "transfer (confirm): object-store bucket to stage the DB copy through" },
        provider:          { type: "string",  description: "transfer (confirm): object-store vendor for the DB copy (default cloudflare_r2; any S3-compatible BackupVendors key)" },
        deployment_id:     { type: "integer", description: "rollback: the prior deployment whose release to roll back to (omit for the release before current)" },
        force:             { type: "boolean", description: "deploy: override a blocking preflight (at-risk audit / deploy hold). Confirm with the user first." },
        app_id:            { type: "integer", description: "update/deploy/sync_status/runner: target app by id" },
        app_name:          { type: "string",  description: "update/deploy/sync_status/runner: target app by name" },
        ruby:              { type: "string",  description: "runner: arbitrary Ruby to execute via `rails runner` inside the live container (mutating = destructive, confirm first)" },
        task:              { type: "string",  description: "runner: a bare rails/rake task name to run in the live container (e.g. db:migrate:status). No arguments/shell." },
        command:           { type: "array", items: { type: "string" }, description: "runner: the program and its arguments, one text each, run as they are inside the live container. Conductor waits up to #{RunAppRunnerTool::DEADLINE}s and does not stop the command after that: on `timed_out` or status `unknown` it may still have run, so check its effect before repeating it. Each run is recorded; stored secrets are hidden in the record and the output" },
        operation:         { type: "string",  enum: %w[reconcile redeploy maintenance live], description: "edge: operation to perform through the app's configured edge" },
        message:           { type: "string",  description: "edge maintenance: message shown while the app is unavailable" },
        path:              { type: "string",  description: "private_http: request path on the app, starting with / (optional ?query)" },
        method:            { type: "string",  enum: %w[GET POST], description: "private_http: HTTP method (default GET)" },
        body:              { description: "private_http: request body for a POST, sent as JSON (object, array, string, number or boolean)" },
        timeout:           { type: "integer", description: "private_http: seconds to wait (default 12, max 15)" },
        name:              { type: "string",  description: "create: app name" },
        repository_url:    { type: "string",  description: "create/update: git repository URL" },
        app_root:          { type: "string",  description: "create/update: MONOREPO ONLY — relative path from the repository root to the Rails app (e.g. apps/web). Git still clones the repository; Kamal and config/deploy.yml, .kamal/secrets, config/master.key and db/seeds.rb are read from here. Omit/blank when the app is the repository root." },
        deploy_method:     { type: "string",  enum: %w[docker native kamal], description: "create (docker|native) / update (docker|native|kamal)" },
        app_type:          { type: "string",  enum: AppType::KEYS, description: "create/update: what the app is. On create it sets fitting defaults (health check path, migrations). Use node for Node.js and Next.js. Default rails" },
        health_check_path: { type: "string",  description: "create/update: path that answers 200 when the app is up. Default /up for rails, / for the others" },
        dockerfile_path:   { type: "string",  description: "create/update: Dockerfile, relative to the repository root" },
        migrates:          { type: "boolean", description: "create/update: run db:migrate before each release. Default true for rails, false for the others" },
        server_id:         { type: "integer", description: "create: server to deploy to (or server_name)" },
        server_name:       { type: "string",  description: "create: server to deploy to (or server_id)" },
        domain:            { type: "string",  description: "create/update: public domain" },
        port:              { type: "integer", description: "create/update: app port" },
        branch:            { type: "string",  description: "create/update: git branch (default main)" },
        notes:             { type: "string",  description: "create/update: free-form deploy notes" },
        deploy_hold:       { type: "boolean", description: "update: hold deploys (preflight blocks) while a thread is owed; false clears" },
        deploy_hold_reason:{ type: "string",  description: "update: why the deploy is held (shown in the preflight block)" },
        seed_on_next_deploy:{ type: "boolean", description: "update: one-shot — run db:seed on the next deploy + record it to the seed ledger, then auto-clear" },
        migrate_command:   { type: "string",  description: "create/update: pre-swap migration command, run from the NEW image in a one-off container on the app's server BEFORE traffic switches (bin/migrate, bin/rails db:migrate, or any command); gets the app's env + migration-only secrets (conductor_app_config set_env scope=migration); a failure stops the deploy. Blank clears" },
        start_before_stop: { type: "boolean", description: "update: Kamal app behind host Caddy — start the new release next to the old one, move the visitors, then stop the old one. The host port changes with every release. Needs migrate_command when the app migrates" },
        seeds_needed:      { type: "boolean", description: "update: false = the app has no deploy seeds (silences the seed-ledger preflight warning)" },
        build_venue:       { type: "string",  enum: %w[control target], description: "update: where the image is built — control (Conductor's box) or target (the app's server)" },
        organization_slug: { type: "string",  description: "create: org slug (defaults to actor's first org)" },
        organization_id:   { type: "integer", description: "create: org id (overrides organization_slug)" }
      },
      required: %w[action]
    }
  }.freeze
end
