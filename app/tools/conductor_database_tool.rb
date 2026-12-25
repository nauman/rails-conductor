# Consolidated database tool: flat `action` enum delegating via EnumDispatch.
class ConductorDatabaseTool
  include EnumDispatch

  ACTIONS = {
    "register_cluster" => RegisterDatabaseClusterTool,
    "provision"        => ProvisionDatabaseTool,
    "backup_now"       => RunBackupTool,
    "backup_config"    => BackupConfigTool,
    "backup_verify"    => VerifyBackupTool
  }.freeze

  DEFINITION = {
    name: "conductor_database",
    description: "Postgres databases. Set `action` to one of: " \
      "register_cluster (register a running postgres container apps can provision on — name, container_name, admin_username, admin_password; server via server_id/server_name; optional port), " \
      "provision (give an app a database — app_id alone is enough: on its server's shared cluster if there is one, else Conductor starts a Postgres for it there and the next deploy gets its URLs; call again to see its status, retry=true after a failure. To create on a named cluster instead, cluster via cluster_id/cluster_name, which returns the URL; OMIT name to follow the convention <app>_production; optional username, and name only to create under a different name), " \
      "backup_now (run an app's DB backup right now and report the real result — app_id/app_name; proves the dump+upload actually works instead of trusting the nightly schedule), " \
      "backup_config (see an app's backups — enabled, status, bucket, schedule, and its credential by name with whether it has an S3 key and secret — plus the org's storage credentials that could upload; app_id/app_name. Optional enabled (false pauses the schedule, true resumes it) and credential_id (repoint to a storage credential with S3 keys in the same organization). Never returns a secret; shows whether a restore has proved the latest dump), " \
      "backup_verify (restore an app's latest dump into an empty throwaway Postgres on its server and record whether it came back — app_id/app_name; read the result with backup_config).",
    input_schema: {
      type: "object",
      properties: {
        action:            { type: "string", enum: %w[register_cluster provision backup_now backup_config backup_verify], description: "Which database operation" },
        app_name:          { type: "string",  description: "backup_now/backup_config: target app by name (or app_id)" },
        enabled:           { type: "boolean", description: "backup_config: false pauses the app's backup schedule, true resumes it" },
        credential_id:     { type: "integer", description: "backup_config: storage credential (with an S3 access key and secret) the backup uploads with; same organization only" },
        name:              { type: "string",  description: "cluster name (register_cluster); for provision, OMIT it and pass app_id to follow the naming convention" },
        server_id:         { type: "integer", description: "register_cluster: host server by id (or server_name)" },
        server_name:       { type: "string",  description: "register_cluster: host server by name (or server_id)" },
        container_name:    { type: "string",  description: "register_cluster: postgres container name" },
        admin_username:    { type: "string",  description: "register_cluster: admin role" },
        admin_password:    { type: "string",  description: "register_cluster: admin role password" },
        port:              { type: "integer", description: "register_cluster: postgres port (default 5432)" },
        cluster_id:        { type: "integer", description: "provision: target cluster by id (or cluster_name)" },
        cluster_name:      { type: "string",  description: "provision: target cluster by name (or cluster_id)" },
        retry:             { type: "boolean", description: "provision: try again after setting up the app's own Postgres failed" },
        username:          { type: "string",  description: "provision: role name. With app_id and no name it follows the app convention (database <app>_production, role <app>); with an explicit name it defaults to that name" },
        app_id:            { type: "integer", description: "provision: app to link the database to; backup_now/backup_config: target app" },
        organization_slug: { type: "string",  description: "org slug (defaults to actor's first org)" },
        organization_id:   { type: "integer", description: "org id (overrides slug)" }
      },
      required: %w[action]
    }
  }.freeze
end
