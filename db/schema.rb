# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2027_01_03_020000) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "abuse_flags", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.text "detail"
    t.string "kind", null: false
    t.bigint "organization_id", null: false
    t.datetime "updated_at", null: false
    t.index ["organization_id"], name: "index_abuse_flags_on_organization_id"
  end

  create_table "api_tokens", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "last_used_at"
    t.string "name", null: false
    t.bigint "organization_id"
    t.string "scope", default: "deploy", null: false
    t.string "token_digest", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["organization_id"], name: "index_api_tokens_on_organization_id"
    t.index ["token_digest"], name: "index_api_tokens_on_token_digest", unique: true
    t.index ["user_id"], name: "index_api_tokens_on_user_id"
  end

  create_table "app_command_runs", force: :cascade do |t|
    t.bigint "app_id"
    t.string "app_name", null: false
    t.jsonb "command", default: [], null: false
    t.datetime "created_at", null: false
    t.integer "exit_code"
    t.datetime "finished_at"
    t.bigint "organization_id", null: false
    t.bigint "server_id"
    t.string "server_name"
    t.string "status", default: "running", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["app_id"], name: "index_app_command_runs_on_app_id"
    t.index ["organization_id"], name: "index_app_command_runs_on_organization_id"
    t.index ["server_id"], name: "index_app_command_runs_on_server_id"
    t.index ["user_id"], name: "index_app_command_runs_on_user_id"
  end

  create_table "app_transfers", force: :cascade do |t|
    t.bigint "app_id", null: false
    t.datetime "created_at", null: false
    t.string "error"
    t.datetime "finished_at"
    t.text "log"
    t.string "mode", default: "transfer", null: false
    t.bigint "organization_id", null: false
    t.string "phase"
    t.bigint "source_server_id"
    t.datetime "started_at"
    t.string "status", default: "pending", null: false
    t.bigint "target_server_id", null: false
    t.datetime "updated_at", null: false
    t.index ["app_id", "created_at"], name: "index_app_transfers_on_app_id_and_created_at"
    t.index ["app_id"], name: "index_app_transfers_on_app_id"
    t.index ["organization_id"], name: "index_app_transfers_on_organization_id"
    t.index ["source_server_id"], name: "index_app_transfers_on_source_server_id"
    t.index ["status"], name: "index_app_transfers_on_status"
    t.index ["target_server_id"], name: "index_app_transfers_on_target_server_id"
  end

  create_table "apps", force: :cascade do |t|
    t.string "app_root"
    t.string "app_type", default: "rails", null: false
    t.boolean "auto_deploy", default: false, null: false
    t.string "branch", default: "main"
    t.string "build_host"
    t.string "build_venue"
    t.string "ci_build_workflow"
    t.datetime "ci_refused_at"
    t.text "ci_refused_detail"
    t.string "ci_refused_reason"
    t.string "container_id"
    t.datetime "container_started_at"
    t.string "container_status", default: "unknown"
    t.datetime "created_at", null: false
    t.string "database_mode", default: "dedicated", null: false
    t.string "database_placement", default: "colocated", null: false
    t.boolean "deploy_hold", default: false, null: false
    t.string "deploy_hold_reason"
    t.string "deploy_method", default: "docker", null: false
    t.text "deploy_runbook"
    t.datetime "deployed_at"
    t.string "dockerfile_path", default: "Dockerfile"
    t.string "domain"
    t.string "health_check_path", default: "/up"
    t.string "image_name"
    t.jsonb "image_visibility"
    t.integer "infra_revision", default: 1, null: false
    t.string "intent", default: "managed", null: false
    t.string "intent_note"
    t.string "kamal_service_name"
    t.datetime "last_status_check_at"
    t.string "maintenance_message"
    t.boolean "maintenance_mode", default: false, null: false
    t.string "migrate_command"
    t.boolean "migrates", default: true, null: false
    t.string "name", null: false
    t.text "notes"
    t.bigint "organization_id"
    t.integer "port"
    t.datetime "release_checked_at"
    t.jsonb "release_state", default: {}, null: false
    t.string "repository_url"
    t.datetime "residue_checked_at"
    t.jsonb "residue_findings", default: [], null: false
    t.datetime "route_checked_at"
    t.text "route_detail"
    t.string "route_status"
    t.string "routed_domain"
    t.boolean "seed_on_next_deploy", default: false, null: false
    t.boolean "seeds_needed", default: true, null: false
    t.boolean "self_describing", default: false, null: false
    t.boolean "self_managed", default: false, null: false
    t.integer "server_id"
    t.string "slug", null: false
    t.boolean "ssl_enabled", default: true
    t.boolean "start_before_stop", default: false, null: false
    t.string "status", default: "stopped"
    t.string "status_check_error"
    t.datetime "updated_at", null: false
    t.boolean "uses_stable_names", default: false, null: false
    t.string "webhook_secret"
    t.index ["container_status"], name: "index_apps_on_container_status"
    t.index ["intent"], name: "index_apps_on_intent"
    t.index ["organization_id"], name: "index_apps_on_organization_id"
    t.index ["server_id"], name: "index_apps_on_server_id"
    t.index ["slug"], name: "index_apps_on_slug", unique: true
    t.index ["status"], name: "index_apps_on_status"
  end

  create_table "backup_restores", force: :cascade do |t|
    t.bigint "app_id", null: false
    t.bigint "backup_id", null: false
    t.bigint "backup_run_id", null: false
    t.datetime "created_at", null: false
    t.bigint "database_id", null: false
    t.text "detail"
    t.datetime "finished_at"
    t.bigint "organization_id", null: false
    t.string "previous_database"
    t.string "status", default: "queued", null: false
    t.string "step"
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["app_id"], name: "index_backup_restores_on_app_id"
    t.index ["app_id"], name: "index_one_active_restore_per_app", unique: true, where: "((status)::text = ANY ((ARRAY['queued'::character varying, 'running'::character varying])::text[]))"
    t.index ["backup_id"], name: "index_backup_restores_on_backup_id"
    t.index ["backup_run_id"], name: "index_backup_restores_on_backup_run_id"
    t.index ["database_id"], name: "index_backup_restores_on_database_id"
    t.index ["organization_id"], name: "index_backup_restores_on_organization_id"
    t.index ["user_id"], name: "index_backup_restores_on_user_id"
  end

  create_table "backup_runs", force: :cascade do |t|
    t.bigint "backup_id", null: false
    t.string "bucket_name"
    t.datetime "created_at", null: false
    t.datetime "dispatched_at", null: false
    t.string "error_message"
    t.datetime "finished_at"
    t.string "object_key"
    t.bigint "size_bytes"
    t.datetime "started_at"
    t.string "status", default: "dispatched", null: false
    t.string "trigger", default: "scheduled", null: false
    t.datetime "updated_at", null: false
    t.index ["backup_id", "dispatched_at"], name: "index_backup_runs_on_backup_id_and_dispatched_at"
    t.index ["backup_id"], name: "index_backup_runs_on_backup_id"
    t.index ["status", "dispatched_at"], name: "index_backup_runs_on_status_and_dispatched_at"
  end

  create_table "backups", force: :cascade do |t|
    t.integer "app_id"
    t.string "bucket_name", null: false
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.integer "credential_id"
    t.boolean "enabled", default: false
    t.string "env_file"
    t.datetime "last_run_at"
    t.datetime "next_run_at"
    t.bigint "organization_id"
    t.string "provider", null: false
    t.integer "retention_days", default: 7
    t.string "schedule", default: "daily"
    t.integer "server_id"
    t.bigint "size_bytes", default: 0
    t.string "status", default: "pending"
    t.datetime "updated_at", null: false
    t.string "verification_note"
    t.string "verification_status", default: "never_tested", null: false
    t.datetime "verified_at"
    t.index ["app_id"], name: "index_backups_on_app_id"
    t.index ["credential_id"], name: "index_backups_on_credential_id"
    t.index ["enabled", "next_run_at"], name: "index_backups_on_enabled_and_next_run_at"
    t.index ["organization_id"], name: "index_backups_on_organization_id"
    t.index ["provider"], name: "index_backups_on_provider"
    t.index ["server_id"], name: "index_backups_on_server_id"
    t.index ["status"], name: "index_backups_on_status"
  end

  create_table "billing_events", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "customer"
    t.string "kind", null: false
    t.string "outcome"
    t.datetime "processed_at"
    t.string "stripe_id", null: false
    t.string "subscription"
    t.datetime "updated_at", null: false
    t.index ["stripe_id"], name: "index_billing_events_on_stripe_id", unique: true
  end

  create_table "conversations", force: :cascade do |t|
    t.jsonb "context", default: {}, null: false
    t.datetime "created_at", null: false
    t.string "status", default: "active", null: false
    t.string "title"
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["created_at"], name: "index_conversations_on_created_at"
    t.index ["status"], name: "index_conversations_on_status"
    t.index ["user_id"], name: "index_conversations_on_user_id"
  end

  create_table "credentials", force: :cascade do |t|
    t.string "account_id"
    t.boolean "active", default: true
    t.text "api_key"
    t.text "api_secret"
    t.string "bucket_name"
    t.integer "consecutive_empty_zone_reads", default: 0, null: false
    t.datetime "created_at", null: false
    t.string "endpoint"
    t.string "jurisdiction"
    t.string "name", null: false
    t.bigint "organization_id"
    t.string "provider", null: false
    t.string "region"
    t.string "storage_vendor"
    t.datetime "updated_at", null: false
    t.datetime "verified_at"
    t.text "zones"
    t.index ["active"], name: "index_credentials_on_active"
    t.index ["organization_id"], name: "index_credentials_on_organization_id"
    t.index ["provider"], name: "index_credentials_on_provider"
  end

  create_table "cron_jobs", force: :cascade do |t|
    t.bigint "app_id"
    t.text "command", null: false
    t.datetime "created_at", null: false
    t.string "cron_expression", null: false
    t.string "name", null: false
    t.bigint "organization_id", null: false
    t.string "schedule", null: false
    t.bigint "server_id", null: false
    t.string "status", default: "enabled", null: false
    t.string "task"
    t.datetime "updated_at", null: false
    t.index ["app_id"], name: "index_cron_jobs_on_app_id"
    t.index ["organization_id"], name: "index_cron_jobs_on_organization_id"
    t.index ["server_id"], name: "index_cron_jobs_on_server_id"
  end

  create_table "database_clusters", force: :cascade do |t|
    t.text "admin_password"
    t.string "admin_username", null: false
    t.string "container_name", null: false
    t.datetime "created_at", null: false
    t.string "kind"
    t.string "name", null: false
    t.datetime "network_alias_attached_at"
    t.string "network_alias_network"
    t.bigint "organization_id", null: false
    t.integer "port", default: 5432
    t.bigint "server_id", null: false
    t.datetime "updated_at", null: false
    t.index ["organization_id"], name: "index_database_clusters_on_organization_id"
    t.index ["server_id"], name: "index_database_clusters_on_server_id"
  end

  create_table "database_pulls", force: :cascade do |t|
    t.bigint "app_id"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.string "local_dump_path"
    t.text "log"
    t.bigint "organization_id"
    t.string "restore_target"
    t.bigint "server_id", null: false
    t.bigint "size_bytes", default: 0, null: false
    t.string "source_database"
    t.string "source_database_url_var", default: "DATABASE_URL", null: false
    t.string "source_env_file"
    t.datetime "started_at"
    t.string "status", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["app_id"], name: "index_database_pulls_on_app_id"
    t.index ["created_at"], name: "index_database_pulls_on_created_at"
    t.index ["organization_id"], name: "index_database_pulls_on_organization_id"
    t.index ["server_id"], name: "index_database_pulls_on_server_id"
    t.index ["status"], name: "index_database_pulls_on_status"
    t.index ["user_id"], name: "index_database_pulls_on_user_id"
  end

  create_table "databases", force: :cascade do |t|
    t.bigint "app_id"
    t.string "companions", default: [], null: false, array: true
    t.datetime "created_at", null: false
    t.bigint "database_cluster_id", null: false
    t.string "detail"
    t.string "name", null: false
    t.bigint "organization_id", null: false
    t.text "password"
    t.string "status", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.string "username", null: false
    t.index ["app_id"], name: "index_databases_on_app_id"
    t.index ["database_cluster_id"], name: "index_databases_on_database_cluster_id"
    t.index ["organization_id"], name: "index_databases_on_organization_id"
  end

  create_table "decommissions", force: :cascade do |t|
    t.bigint "app_id", null: false
    t.datetime "created_at", null: false
    t.boolean "dry_run", default: false, null: false
    t.text "findings"
    t.datetime "finished_at"
    t.text "log"
    t.bigint "organization_id", null: false
    t.string "phase"
    t.bigint "server_id", null: false
    t.datetime "started_at"
    t.string "status", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.index ["app_id", "created_at"], name: "index_decommissions_on_app_id_and_created_at"
    t.index ["app_id"], name: "index_decommissions_on_app_id"
    t.index ["organization_id"], name: "index_decommissions_on_organization_id"
    t.index ["server_id"], name: "index_decommissions_on_server_id"
    t.index ["status"], name: "index_decommissions_on_status"
  end

  create_table "deploy_checklist_items", force: :cascade do |t|
    t.bigint "app_id", null: false
    t.string "content", null: false
    t.datetime "created_at", null: false
    t.boolean "done", default: false, null: false
    t.datetime "done_at"
    t.integer "position", default: 0, null: false
    t.boolean "required", default: true, null: false
    t.datetime "updated_at", null: false
    t.index ["app_id", "position"], name: "index_deploy_checklist_items_on_app_id_and_position"
    t.index ["app_id"], name: "index_deploy_checklist_items_on_app_id"
  end

  create_table "deploy_keys", force: :cascade do |t|
    t.bigint "app_id", null: false
    t.datetime "created_at", null: false
    t.string "fingerprint"
    t.text "private_key", null: false
    t.text "public_key", null: false
    t.datetime "updated_at", null: false
    t.index ["app_id"], name: "index_deploy_keys_on_app_id", unique: true
  end

  create_table "deployments", force: :cascade do |t|
    t.bigint "app_id"
    t.integer "app_sequence"
    t.string "cause_class"
    t.string "commit_sha"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.string "deploy_method"
    t.boolean "forced", default: false, null: false
    t.integer "infra_revision"
    t.string "kind", default: "deploy", null: false
    t.text "log"
    t.jsonb "migration"
    t.text "preflight_snapshot"
    t.string "release_version"
    t.bigint "script_id"
    t.bigint "server_id"
    t.datetime "started_at"
    t.string "status", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.jsonb "verification"
    t.index ["app_id", "app_sequence"], name: "index_deployments_on_app_id_and_app_sequence", unique: true
    t.index ["app_id", "deploy_method", "status"], name: "index_deployments_on_app_id_and_deploy_method_and_status"
    t.index ["app_id"], name: "idx_one_active_deploy_per_app", unique: true, where: "((status)::text = ANY ((ARRAY['pending'::character varying, 'building'::character varying, 'deploying'::character varying])::text[]))"
    t.index ["app_id"], name: "index_deployments_on_app_id"
    t.index ["script_id"], name: "index_deployments_on_script_id"
    t.index ["server_id"], name: "index_deployments_on_server_id"
    t.index ["status"], name: "index_deployments_on_status"
    t.index ["user_id"], name: "index_deployments_on_user_id"
  end

  create_table "env_variables", force: :cascade do |t|
    t.integer "app_id", null: false
    t.datetime "created_at", null: false
    t.string "key", null: false
    t.string "scope", default: "runtime", null: false
    t.boolean "secret", default: false
    t.datetime "updated_at", null: false
    t.text "value"
    t.index ["app_id", "key"], name: "index_env_variables_on_app_id_and_key", unique: true
    t.index ["app_id"], name: "index_env_variables_on_app_id"
  end

  create_table "infra_revisions", force: :cascade do |t|
    t.bigint "app_id", null: false
    t.jsonb "changes_made", default: {}, null: false
    t.datetime "created_at", null: false
    t.string "reason"
    t.integer "revision", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["app_id", "revision"], name: "index_infra_revisions_on_app_id_and_revision", unique: true
    t.index ["app_id"], name: "index_infra_revisions_on_app_id"
    t.index ["user_id"], name: "index_infra_revisions_on_user_id"
  end

  create_table "invitations", force: :cascade do |t|
    t.datetime "accepted_at"
    t.datetime "created_at", null: false
    t.string "email", null: false
    t.bigint "invited_by_id"
    t.bigint "organization_id", null: false
    t.integer "role", default: 0, null: false
    t.string "token", null: false
    t.datetime "updated_at", null: false
    t.index ["invited_by_id"], name: "index_invitations_on_invited_by_id"
    t.index ["organization_id"], name: "index_invitations_on_organization_id"
    t.index ["token"], name: "index_invitations_on_token", unique: true
  end

  create_table "jazari_anchors", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "key", null: false
    t.bigint "scope_id", null: false
    t.string "scope_type", null: false
    t.datetime "updated_at", null: false
    t.index ["scope_type", "scope_id", "key"], name: "index_jazari_anchors_on_scope_type_and_scope_id_and_key", unique: true
  end

  create_table "jazari_recipes", force: :cascade do |t|
    t.jsonb "checklist", default: [], null: false
    t.datetime "created_at", null: false
    t.text "description", default: "", null: false
    t.string "recipe_id", null: false
    t.string "run_policy", default: "unrestricted", null: false
    t.string "topic", null: false
    t.datetime "updated_at", null: false
    t.integer "version", default: 1, null: false
    t.index ["recipe_id"], name: "index_jazari_recipes_on_recipe_id", unique: true
    t.check_constraint "run_policy::text = ANY (ARRAY['unrestricted'::character varying, 'once_per_calendar_day'::character varying]::text[])", name: "jazari_recipes_run_policy_chk"
  end

  create_table "jazari_runbooks", force: :cascade do |t|
    t.jsonb "checklist", default: [], null: false
    t.datetime "created_at", null: false
    t.text "description", default: "", null: false
    t.integer "lock_version", default: 0, null: false
    t.string "origin"
    t.string "recipe_id", null: false
    t.bigint "runbookable_id", null: false
    t.string "runbookable_type", null: false
    t.string "topic", null: false
    t.datetime "updated_at", null: false
    t.index ["recipe_id"], name: "index_jazari_runbooks_on_recipe_id"
    t.index ["runbookable_type", "runbookable_id"], name: "index_jazari_runbooks_on_runbookable_type_and_runbookable_id", unique: true
  end

  create_table "jazari_runs", force: :cascade do |t|
    t.string "actor_ref", null: false
    t.jsonb "checklist_snapshot", null: false
    t.datetime "created_at", null: false
    t.jsonb "evidence", default: [], null: false
    t.timestamptz "finished_at"
    t.string "idempotency_policy", default: "unrestricted", null: false
    t.integer "lock_version", default: 0, null: false
    t.string "outcome"
    t.string "recipe_id", null: false
    t.string "source_digest", null: false
    t.timestamptz "started_at", null: false
    t.date "started_on", null: false
    t.bigint "subject_id"
    t.string "subject_type"
    t.jsonb "ticks", default: [], null: false
    t.datetime "updated_at", null: false
    t.index "recipe_id, COALESCE(subject_type, ''::character varying), COALESCE(subject_id, (0)::bigint), started_on", name: "jazari_runs_once_per_day_idx", unique: true, where: "((idempotency_policy)::text = 'once_per_calendar_day'::text)"
    t.index ["recipe_id", "started_at"], name: "index_jazari_runs_on_recipe_id_and_started_at"
    t.index ["subject_type", "subject_id", "started_at"], name: "idx_on_subject_type_subject_id_started_at_528a3eaaa5"
    t.check_constraint "idempotency_policy::text = ANY (ARRAY['unrestricted'::character varying, 'once_per_calendar_day'::character varying]::text[])", name: "jazari_runs_idempotency_policy_chk"
    t.check_constraint "started_on = (started_at AT TIME ZONE 'UTC'::text)::date", name: "jazari_runs_started_on_utc_chk"
    t.check_constraint "subject_type IS NULL AND subject_id IS NULL OR subject_type IS NOT NULL AND subject_id IS NOT NULL", name: "jazari_runs_subject_pair_chk"
  end

  create_table "mcp_calls", force: :cascade do |t|
    t.jsonb "arguments", default: {}, null: false
    t.datetime "created_at", null: false
    t.integer "duration_ms"
    t.text "error"
    t.bigint "organization_id"
    t.text "result"
    t.string "status", default: "success", null: false
    t.string "tool_name", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["created_at"], name: "index_mcp_calls_on_created_at"
    t.index ["organization_id"], name: "index_mcp_calls_on_organization_id"
    t.index ["user_id"], name: "index_mcp_calls_on_user_id"
  end

  create_table "memberships", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "organization_id", null: false
    t.integer "role", default: 0, null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["organization_id"], name: "index_memberships_on_organization_id"
    t.index ["user_id", "organization_id"], name: "index_memberships_on_user_id_and_organization_id", unique: true
    t.index ["user_id"], name: "index_memberships_on_user_id"
  end

  create_table "messages", force: :cascade do |t|
    t.text "content"
    t.bigint "conversation_id", null: false
    t.datetime "created_at", null: false
    t.string "role", null: false
    t.integer "sequence", default: 0, null: false
    t.string "status", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.index ["conversation_id", "sequence"], name: "index_messages_on_conversation_id_and_sequence"
    t.index ["conversation_id"], name: "index_messages_on_conversation_id"
  end

  create_table "oauth_access_grants", force: :cascade do |t|
    t.bigint "application_id", null: false
    t.string "code_challenge"
    t.string "code_challenge_method"
    t.datetime "created_at", null: false
    t.integer "expires_in", null: false
    t.bigint "organization_id"
    t.text "redirect_uri", null: false
    t.string "resource"
    t.bigint "resource_owner_id", null: false
    t.datetime "revoked_at"
    t.string "scopes", default: "", null: false
    t.string "token", null: false
    t.index ["application_id"], name: "index_oauth_access_grants_on_application_id"
    t.index ["organization_id"], name: "index_oauth_access_grants_on_organization_id"
    t.index ["resource_owner_id"], name: "index_oauth_access_grants_on_resource_owner_id"
    t.index ["token"], name: "index_oauth_access_grants_on_token", unique: true
  end

  create_table "oauth_access_tokens", force: :cascade do |t|
    t.bigint "application_id", null: false
    t.datetime "created_at", null: false
    t.integer "expires_in"
    t.bigint "organization_id"
    t.string "previous_refresh_token", default: "", null: false
    t.string "refresh_token"
    t.string "resource"
    t.bigint "resource_owner_id"
    t.datetime "revoked_at"
    t.string "scopes"
    t.string "token", null: false
    t.index ["application_id"], name: "index_oauth_access_tokens_on_application_id"
    t.index ["organization_id"], name: "index_oauth_access_tokens_on_organization_id"
    t.index ["refresh_token"], name: "index_oauth_access_tokens_on_refresh_token", unique: true
    t.index ["resource_owner_id"], name: "index_oauth_access_tokens_on_resource_owner_id"
    t.index ["token"], name: "index_oauth_access_tokens_on_token", unique: true
  end

  create_table "oauth_applications", force: :cascade do |t|
    t.boolean "confidential", default: true, null: false
    t.datetime "created_at", null: false
    t.string "name", null: false
    t.text "redirect_uri", null: false
    t.string "scopes", default: "", null: false
    t.string "secret", null: false
    t.string "uid", null: false
    t.datetime "updated_at", null: false
    t.index ["uid"], name: "index_oauth_applications_on_uid", unique: true
  end

  create_table "organizations", force: :cascade do |t|
    t.jsonb "billing_notices", default: {}, null: false
    t.datetime "card_verified_at"
    t.string "complimentary_plan"
    t.date "complimentary_until"
    t.datetime "created_at", null: false
    t.datetime "github_app_granted_at"
    t.string "name", null: false
    t.datetime "onboarded_at"
    t.string "signup_source"
    t.string "stripe_checkout_session_id"
    t.string "stripe_customer_id"
    t.string "stripe_setup_intent_id"
    t.datetime "trial_ends_at"
    t.string "trust_level", default: "trusted", null: false
    t.datetime "updated_at", null: false
    t.index ["stripe_customer_id"], name: "index_organizations_on_stripe_customer_id", unique: true
    t.index ["trust_level"], name: "index_organizations_on_trust_level"
  end

  create_table "passwordless_sessions", force: :cascade do |t|
    t.integer "authenticatable_id"
    t.string "authenticatable_type"
    t.datetime "claimed_at", precision: nil
    t.datetime "created_at", null: false
    t.datetime "expires_at", precision: nil, null: false
    t.string "identifier", null: false
    t.datetime "timeout_at", precision: nil, null: false
    t.string "token_digest", null: false
    t.datetime "updated_at", null: false
    t.index ["authenticatable_type", "authenticatable_id"], name: "authenticatable"
    t.index ["identifier"], name: "index_passwordless_sessions_on_identifier", unique: true
  end

  create_table "script_runs", force: :cascade do |t|
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.text "log"
    t.bigint "script_id", null: false
    t.bigint "server_id", null: false
    t.datetime "started_at"
    t.string "status", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["script_id"], name: "index_script_runs_on_script_id"
    t.index ["server_id"], name: "index_script_runs_on_server_id"
    t.index ["status"], name: "index_script_runs_on_status"
  end

  create_table "scripts", force: :cascade do |t|
    t.text "body", null: false
    t.boolean "built_in", default: false, null: false
    t.datetime "created_at", null: false
    t.text "description"
    t.string "name", null: false
    t.bigint "organization_id"
    t.string "script_type", default: "provision", null: false
    t.datetime "updated_at", null: false
    t.index ["name", "organization_id"], name: "index_scripts_on_name_and_organization_id", unique: true
    t.index ["organization_id"], name: "index_scripts_on_organization_id"
    t.index ["script_type"], name: "index_scripts_on_script_type"
  end

  create_table "seed_applications", force: :cascade do |t|
    t.bigint "app_id", null: false
    t.datetime "applied_at"
    t.datetime "created_at", null: false
    t.string "digest"
    t.text "output"
    t.string "status", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.index ["app_id"], name: "index_seed_applications_on_app_id"
  end

  create_table "servers", force: :cascade do |t|
    t.string "agent_token"
    t.string "agent_url"
    t.string "ask_token"
    t.boolean "build_role", default: false, null: false
    t.integer "caddy_port"
    t.integer "cpu_cores"
    t.integer "cpu_percent", default: 0
    t.datetime "created_at", null: false
    t.integer "disk_percent", default: 0
    t.datetime "edge_checked_at"
    t.string "edge_detail"
    t.string "edge_type"
    t.string "hostname"
    t.string "ip_address"
    t.datetime "last_audit_at"
    t.jsonb "last_audit_findings"
    t.string "last_audit_status"
    t.datetime "last_harden_at"
    t.text "last_harden_log"
    t.string "last_harden_status"
    t.datetime "last_package_install_at"
    t.text "last_package_install_log"
    t.string "last_package_install_packages"
    t.string "last_package_install_status"
    t.datetime "last_prepare_at"
    t.jsonb "last_prepare_log"
    t.string "last_prepare_status"
    t.datetime "last_recovery_at"
    t.text "last_recovery_report"
    t.datetime "last_seen_at"
    t.datetime "last_swap_reclaim_at"
    t.text "last_swap_reclaim_log"
    t.string "last_swap_reclaim_status"
    t.datetime "last_update_at"
    t.text "last_update_log"
    t.string "last_update_scope"
    t.string "last_update_status"
    t.decimal "load_average", precision: 6, scale: 2
    t.integer "memory_total_mb", default: 0
    t.integer "memory_used_mb", default: 0
    t.integer "metrics_failure_count", default: 0, null: false
    t.datetime "metrics_updated_at"
    t.string "name", null: false
    t.bigint "organization_id"
    t.string "ownership_nonce"
    t.datetime "ownership_verified_at"
    t.string "provider"
    t.datetime "rebooting_at"
    t.string "region"
    t.bigint "ssh_key_id"
    t.integer "ssh_port", default: 22
    t.string "ssh_user", default: "deploy"
    t.string "status", default: "inactive"
    t.datetime "updated_at", null: false
    t.integer "uptime_seconds", default: 0, null: false
    t.bigint "user_id"
    t.index ["ask_token"], name: "index_servers_on_ask_token", unique: true
    t.index ["organization_id", "name"], name: "index_servers_on_organization_id_and_name", unique: true
    t.index ["organization_id"], name: "index_servers_on_organization_id"
    t.index ["ssh_key_id"], name: "index_servers_on_ssh_key_id"
    t.index ["status"], name: "index_servers_on_status"
  end

  create_table "signup_intents", force: :cascade do |t|
    t.datetime "consumed_at"
    t.datetime "created_at", null: false
    t.string "email", null: false
    t.string "email_digest", null: false
    t.datetime "expires_at", null: false
    t.string "ip"
    t.string "ip_prefix"
    t.datetime "terms_accepted_at", null: false
    t.string "token_digest", null: false
    t.datetime "updated_at", null: false
    t.index ["email_digest"], name: "index_signup_intents_on_email_digest"
    t.index ["ip_prefix", "consumed_at"], name: "index_signup_intents_on_ip_prefix_and_consumed_at"
    t.index ["token_digest"], name: "index_signup_intents_on_token_digest", unique: true
  end

  create_table "site_checks", force: :cascade do |t|
    t.bigint "app_id", null: false
    t.datetime "checked_at", null: false
    t.integer "connect_ms"
    t.datetime "created_at", null: false
    t.integer "dns_ms"
    t.string "error"
    t.integer "status_code"
    t.integer "tls_ms"
    t.integer "total_ms"
    t.integer "ttfb_ms"
    t.boolean "up", default: false, null: false
    t.datetime "updated_at", null: false
    t.boolean "via_cdn", default: false, null: false
    t.index ["app_id", "checked_at"], name: "index_site_checks_on_app_id_and_checked_at"
    t.index ["app_id"], name: "index_site_checks_on_app_id"
  end

  create_table "ssh_keys", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "fingerprint"
    t.string "key_type"
    t.string "name", null: false
    t.bigint "organization_id"
    t.text "passphrase"
    t.text "private_key", null: false
    t.text "public_key"
    t.datetime "updated_at", null: false
    t.index ["fingerprint"], name: "index_ssh_keys_on_fingerprint"
    t.index ["name", "organization_id"], name: "index_ssh_keys_on_name_and_organization_id", unique: true
    t.index ["organization_id"], name: "index_ssh_keys_on_organization_id"
  end

  create_table "storage_buckets", force: :cascade do |t|
    t.bigint "app_id"
    t.string "cloudflare_account_id", null: false
    t.datetime "created_at", null: false
    t.string "name", null: false
    t.bigint "organization_id", null: false
    t.datetime "updated_at", null: false
    t.index ["app_id"], name: "index_storage_buckets_on_app_id"
    t.index ["cloudflare_account_id", "name"], name: "index_storage_buckets_on_cloudflare_account_id_and_name", unique: true
    t.index ["organization_id"], name: "index_storage_buckets_on_organization_id"
  end

  create_table "subscriptions", force: :cascade do |t|
    t.integer "amount"
    t.datetime "cancel_at"
    t.datetime "created_at", null: false
    t.string "currency"
    t.datetime "current_period_end"
    t.datetime "ended_at"
    t.string "interval"
    t.bigint "organization_id", null: false
    t.datetime "past_due_since"
    t.string "plan"
    t.string "status", null: false
    t.string "stripe_id", null: false
    t.datetime "updated_at", null: false
    t.index ["organization_id"], name: "index_subscriptions_on_organization_id", unique: true
    t.index ["stripe_id"], name: "index_subscriptions_on_stripe_id", unique: true
  end

  create_table "tool_executions", force: :cascade do |t|
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.bigint "message_id", null: false
    t.datetime "started_at"
    t.string "status", default: "pending", null: false
    t.jsonb "tool_input", default: {}, null: false
    t.string "tool_name", null: false
    t.jsonb "tool_output"
    t.datetime "updated_at", null: false
    t.index ["message_id"], name: "index_tool_executions_on_message_id"
    t.index ["status"], name: "index_tool_executions_on_status"
    t.index ["tool_name"], name: "index_tool_executions_on_tool_name"
  end

  create_table "trust_events", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "from_level", null: false
    t.bigint "organization_id", null: false
    t.string "reason", null: false
    t.string "to_level", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["organization_id"], name: "index_trust_events_on_organization_id"
    t.index ["user_id"], name: "index_trust_events_on_user_id"
  end

  create_table "users", force: :cascade do |t|
    t.boolean "admin", default: false, null: false
    t.datetime "created_at", null: false
    t.string "email", null: false
    t.datetime "email_verified_at"
    t.string "name"
    t.datetime "updated_at", null: false
    t.index ["email"], name: "index_users_on_email", unique: true
  end

  add_foreign_key "abuse_flags", "organizations"
  add_foreign_key "api_tokens", "organizations"
  add_foreign_key "api_tokens", "users"
  add_foreign_key "app_command_runs", "apps", on_delete: :nullify
  add_foreign_key "app_command_runs", "organizations"
  add_foreign_key "app_command_runs", "servers", on_delete: :nullify
  add_foreign_key "app_command_runs", "users", on_delete: :nullify
  add_foreign_key "app_transfers", "apps"
  add_foreign_key "app_transfers", "organizations"
  add_foreign_key "app_transfers", "servers", column: "source_server_id"
  add_foreign_key "app_transfers", "servers", column: "target_server_id"
  add_foreign_key "apps", "organizations"
  add_foreign_key "apps", "servers"
  add_foreign_key "backup_restores", "apps"
  add_foreign_key "backup_restores", "backup_runs"
  add_foreign_key "backup_restores", "backups"
  add_foreign_key "backup_restores", "databases"
  add_foreign_key "backup_restores", "organizations"
  add_foreign_key "backup_restores", "users", on_delete: :nullify
  add_foreign_key "backup_runs", "backups"
  add_foreign_key "backups", "apps"
  add_foreign_key "backups", "credentials"
  add_foreign_key "backups", "organizations"
  add_foreign_key "backups", "servers"
  add_foreign_key "conversations", "users"
  add_foreign_key "credentials", "organizations"
  add_foreign_key "cron_jobs", "apps"
  add_foreign_key "cron_jobs", "organizations"
  add_foreign_key "cron_jobs", "servers"
  add_foreign_key "database_clusters", "organizations"
  add_foreign_key "database_clusters", "servers"
  add_foreign_key "database_pulls", "apps"
  add_foreign_key "database_pulls", "organizations"
  add_foreign_key "database_pulls", "servers"
  add_foreign_key "database_pulls", "users"
  add_foreign_key "databases", "apps"
  add_foreign_key "databases", "database_clusters"
  add_foreign_key "databases", "organizations"
  add_foreign_key "decommissions", "apps"
  add_foreign_key "decommissions", "organizations"
  add_foreign_key "decommissions", "servers"
  add_foreign_key "deploy_checklist_items", "apps"
  add_foreign_key "deploy_keys", "apps"
  add_foreign_key "deployments", "apps"
  add_foreign_key "deployments", "scripts"
  add_foreign_key "deployments", "servers"
  add_foreign_key "deployments", "users"
  add_foreign_key "env_variables", "apps"
  add_foreign_key "infra_revisions", "apps"
  add_foreign_key "infra_revisions", "users"
  add_foreign_key "invitations", "organizations"
  add_foreign_key "invitations", "users", column: "invited_by_id"
  add_foreign_key "mcp_calls", "organizations"
  add_foreign_key "mcp_calls", "users"
  add_foreign_key "memberships", "organizations"
  add_foreign_key "memberships", "users"
  add_foreign_key "messages", "conversations"
  add_foreign_key "oauth_access_grants", "oauth_applications", column: "application_id"
  add_foreign_key "oauth_access_grants", "organizations"
  add_foreign_key "oauth_access_tokens", "oauth_applications", column: "application_id"
  add_foreign_key "oauth_access_tokens", "organizations"
  add_foreign_key "script_runs", "scripts"
  add_foreign_key "script_runs", "servers"
  add_foreign_key "scripts", "organizations"
  add_foreign_key "seed_applications", "apps"
  add_foreign_key "servers", "organizations"
  add_foreign_key "servers", "ssh_keys"
  add_foreign_key "site_checks", "apps"
  add_foreign_key "ssh_keys", "organizations"
  add_foreign_key "storage_buckets", "apps"
  add_foreign_key "storage_buckets", "organizations"
  add_foreign_key "subscriptions", "organizations"
  add_foreign_key "tool_executions", "messages"
  add_foreign_key "trust_events", "organizations"
  add_foreign_key "trust_events", "users"
end
