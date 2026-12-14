class AddDeployFrictionFields < ActiveRecord::Migration[8.0]
  # Five independent facts a deploy needed and could not record:
  #
  #   deployments.app_sequence — the per-app deploy number. Deployment ids are
  #     fleet-wide, so an app's own history has gaps wherever another app deployed
  #     in between, and a gap reads as a missing deploy.
  #   deployments.migration / .verification — the pre-swap migration's command,
  #     exit code and output, and the post-deploy checks, so "succeeded" carries
  #     its evidence instead of asking someone to go and look.
  #   apps.migrate_command — the app's own migration command, run from the NEW
  #     image before traffic moves. Nil keeps every existing app on today's path.
  #   apps.seeds_needed — an app with no deploy seeds can say so, instead of the
  #     preflight asking about a ledger that will never have an entry.
  #   env_variables.scope — "migration" keys reach the pre-swap migration and
  #     nothing else. Runtime is the default, so every existing reader keeps
  #     seeing exactly what it saw.
  #   servers.last_audit_findings — what the last audit actually found, so a
  #     warning can name it rather than say "needs attention".
  def up
    add_column :deployments, :app_sequence, :integer
    add_column :deployments, :migration, :jsonb
    add_column :deployments, :verification, :jsonb

    execute <<~SQL
      UPDATE deployments
         SET app_sequence = numbered.seq
        FROM (SELECT id, ROW_NUMBER() OVER (PARTITION BY app_id ORDER BY created_at, id) AS seq
                FROM deployments) AS numbered
       WHERE deployments.id = numbered.id
    SQL
    add_index :deployments, [ :app_id, :app_sequence ], unique: true

    add_column :apps, :migrate_command, :string
    add_column :apps, :seeds_needed, :boolean, default: true, null: false

    add_column :env_variables, :scope, :string, default: "runtime", null: false

    add_column :servers, :last_audit_findings, :jsonb
  end

  def down
    remove_column :servers, :last_audit_findings
    remove_column :env_variables, :scope
    remove_column :apps, :seeds_needed
    remove_column :apps, :migrate_command
    remove_index :deployments, [ :app_id, :app_sequence ]
    remove_column :deployments, :verification
    remove_column :deployments, :migration
    remove_column :deployments, :app_sequence
  end
end
