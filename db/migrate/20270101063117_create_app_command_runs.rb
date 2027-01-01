class CreateAppCommandRuns < ActiveRecord::Migration[8.1]
  def change
    # Who ran which command in which app. Names are copied, so that the record still says
    # something after the app or the server is gone.
    create_table :app_command_runs do |t|
      t.references :organization, null: false, foreign_key: true
      t.references :app, foreign_key: { on_delete: :nullify }
      t.references :server, foreign_key: { on_delete: :nullify }
      t.references :user, foreign_key: { on_delete: :nullify }
      t.string :app_name, null: false
      t.string :server_name
      t.jsonb :command, null: false, default: []
      t.string :status, null: false, default: "running"
      t.integer :exit_code
      t.datetime :finished_at
      t.timestamps
    end
  end
end
