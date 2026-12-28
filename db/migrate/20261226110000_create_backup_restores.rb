class CreateBackupRestores < ActiveRecord::Migration[8.1]
  def change
    create_table :backup_restores do |t|
      t.references :organization, null: false, foreign_key: true
      t.references :app, null: false, foreign_key: true, index: false
      t.references :backup, null: false, foreign_key: true
      t.references :backup_run, null: false, foreign_key: true
      t.references :database, null: false, foreign_key: true
      t.references :user, foreign_key: { on_delete: :nullify }
      t.string :status, null: false, default: "queued"
      t.string :step
      t.text :detail
      # What the database it replaced is called now, for as long as it is kept.
      t.string :previous_database
      t.datetime :finished_at
      t.timestamps
      t.index :app_id
      t.index :app_id, unique: true, where: "status IN ('queued', 'running')", name: "index_one_active_restore_per_app"
    end
    # Where a dump went. The backup may point somewhere else by the time it is needed.
    add_column :backup_runs, :bucket_name, :string
  end
end
