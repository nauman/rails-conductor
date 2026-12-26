# Consolidated app-config tool: flat `action` enum delegating via EnumDispatch.
# Kept separate from conductor_app so each tool's param union stays small.
class ConductorAppConfigTool
  include EnumDispatch

  ACTIONS = {
    "set_env"         => SetEnvVariableTool,
    "generate_env"    => GenerateEnvVariableTool,
    "unset_env"       => UnsetEnvVariableTool,
    "gen_deploy_key"  => GenerateDeployKeyTool,
    "install_webhook" => InstallWebhookTool,
    "set_registry"    => SetRegistryCredentialTool
  }.freeze

  DEFINITION = {
    name: "conductor_app_config",
    description: "App configuration. Set `action` to one of: " \
      "set_env (create/update an env var on an app — app_id/app_name, key, value, optional secret; scope: 'migration' stores a migration-only secret that reaches the pre-swap migrate_command and never the running app — e.g. a schema-owner MIGRATOR_DATABASE_URL), " \
      "generate_env (make a random secret inside Conductor and store it on an app — app_id/app_name, key, optional format hex|base64, bytes, replace. The value is never returned, so it is the way to set a password or key nobody needs to know), " \
      "unset_env (remove an env var from an app — app_id/app_name, key, optional scope; idempotent. Use to drop a manual DATABASE_URL on a dedicated app so the derived DSN takes over), " \
      "gen_deploy_key (generate a read-only SSH deploy key for the app's private repo — app_id/app_name), " \
      "install_webhook (wire push-to-deploy — install a GitHub push webhook pointing at Conductor + enable auto_deploy in one call; needs an org GitHub token — app_id/app_name), " \
      "set_registry (store the ORGANIZATION's container-registry login once — username, password, optional registry_server (default docker.io), optional organization; every kamal app without its own KAMAL_REGISTRY_PASSWORD uses it. Never type the password here: pipe it via `bin/conductor set-registry <org> <username> [--server <host>]`, or pass adopt_from_app (an app id or name) to copy that app's stored KAMAL_REGISTRY_PASSWORD and username into the org credential inside Conductor — the secret never enters the input or the reply; the source must be in the same organization; or apply_to_app (an app id or name) to copy the organization's stored login into a GRANDFATHERED app's own KAMAL_REGISTRY_PASSWORD inside Conductor — no secret in the input or the reply; re-apply after a rotation).",
    input_schema: {
      type: "object",
      properties: {
        action:            { type: "string", enum: %w[set_env generate_env unset_env gen_deploy_key install_webhook set_registry], description: "Which config operation" },
        app_id:            { type: "integer", description: "target app by id" },
        app_name:          { type: "string",  description: "target app by name" },
        key:               { type: "string",  description: "set_env/generate_env: variable name (UPPER_SNAKE_CASE)" },
        format:            { type: "string",  enum: %w[hex base64], description: "generate_env: hex (default) or base64, for a program that wants a key of an exact number of bytes" },
        bytes:             { type: "integer", description: "generate_env: random bytes, 16 to 64 (default 32)" },
        replace:           { type: "boolean", description: "generate_env: needed to change a variable that is already set" },
        value:             { type: "string",  description: "set_env: variable value. For SECRETS, do NOT paste the literal here (it enters the transcript) — instead pipe it in via `bin/conductor set-env <app> <key> --secret` (stdin → TLS body), never argv. See documents/guides/mcp.md." },
        secret:            { type: "boolean", description: "set_env: mark the value secret (masked in UI)" },
        scope:             { type: "string",  enum: %w[runtime migration], description: "set_env/unset_env: 'runtime' (default) is given to the app's containers; 'migration' is given ONLY to the pre-swap migration (always secret)" },
        username:          { type: "string",  description: "set_registry: the registry login (e.g. the Docker Hub account)" },
        password:          { type: "string",  description: "set_registry: the registry password or access token. Do NOT paste it here — pipe it via `bin/conductor set-registry`." },
        registry_server:   { type: "string",  description: "set_registry: registry host (default docker.io)" },
        apply_to_app:      { type: "string",  description: "set_registry: app id or name of a GRANDFATHERED kamal app (its registry is in its repo, so it cannot inherit) that gets the organization's stored login copied into its own KAMAL_REGISTRY_PASSWORD. Server-side; never returned. Same organization only. Name registry_server unless the app sets KAMAL_REGISTRY_SERVER." },
        adopt_from_app:    { type: "string",  description: "set_registry: app id or name whose stored KAMAL_REGISTRY_PASSWORD (and KAMAL_REGISTRY_USERNAME) become the organization's registry login. Copied server-side; never returned. Same organization only; refused if that app has no registry password." },
        organization_slug: { type: "string",  description: "set_env: org slug fallback when the app is unscoped; set_registry: the org" },
        organization_id:   { type: "integer", description: "set_env: org id fallback (overrides slug); set_registry: the org" }
      },
      required: %w[action]
    }
  }.freeze
end
