# Consolidated app-config tool: flat `action` enum delegating via EnumDispatch.
# Kept separate from conductor_app so each tool's param union stays small.
class ConductorAppConfigTool
  include EnumDispatch

  ACTIONS = {
    "set_env"         => SetEnvVariableTool,
    "unset_env"       => UnsetEnvVariableTool,
    "gen_deploy_key"  => GenerateDeployKeyTool,
    "install_webhook" => InstallWebhookTool
  }.freeze

  DEFINITION = {
    name: "conductor_app_config",
    description: "App configuration. Set `action` to one of: " \
      "set_env (create/update an env var on an app — app_id/app_name, key, value, optional secret; scope: 'migration' stores a migration-only secret that reaches the pre-swap migrate_command and never the running app — e.g. a schema-owner MIGRATOR_DATABASE_URL), " \
      "unset_env (remove an env var from an app — app_id/app_name, key, optional scope; idempotent. Use to drop a manual DATABASE_URL on a dedicated app so the derived DSN takes over), " \
      "gen_deploy_key (generate a read-only SSH deploy key for the app's private repo — app_id/app_name), " \
      "install_webhook (wire push-to-deploy — install a GitHub push webhook pointing at Conductor + enable auto_deploy in one call; needs an org GitHub token — app_id/app_name).",
    input_schema: {
      type: "object",
      properties: {
        action:            { type: "string", enum: %w[set_env unset_env gen_deploy_key install_webhook], description: "Which config operation" },
        app_id:            { type: "integer", description: "target app by id" },
        app_name:          { type: "string",  description: "target app by name" },
        key:               { type: "string",  description: "set_env: variable name (UPPER_SNAKE_CASE)" },
        value:             { type: "string",  description: "set_env: variable value. For SECRETS, do NOT paste the literal here (it enters the transcript) — instead pipe it in via `bin/conductor set-env <app> <key> --secret` (stdin → TLS body), never argv. See documents/guides/mcp.md." },
        secret:            { type: "boolean", description: "set_env: mark the value secret (masked in UI)" },
        scope:             { type: "string",  enum: %w[runtime migration], description: "set_env/unset_env: 'runtime' (default) is given to the app's containers; 'migration' is given ONLY to the pre-swap migration (always secret)" },
        organization_slug: { type: "string",  description: "set_env: org slug fallback when the app is unscoped" },
        organization_id:   { type: "integer", description: "set_env: org id fallback (overrides slug)" }
      },
      required: %w[action]
    }
  }.freeze
end
