class AddStartBeforeStopToApps < ActiveRecord::Migration[8.1]
  def change
    add_column :apps, :start_before_stop, :boolean, default: false, null: false
  end
end
