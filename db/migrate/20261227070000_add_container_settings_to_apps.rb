# What a docker app's container is given besides its environment, and where its image
# comes from when Conductor does not build it. Nothing changes for an existing app.
class AddContainerSettingsToApps < ActiveRecord::Migration[8.1]
  def change
    add_column :apps, :source_image, :string
    add_column :apps, :volumes, :jsonb, null: false, default: []
    add_column :apps, :memory_limit, :string
    add_column :apps, :cpu_limit, :decimal, precision: 5, scale: 2
    add_column :apps, :pids_limit, :integer
  end
end
