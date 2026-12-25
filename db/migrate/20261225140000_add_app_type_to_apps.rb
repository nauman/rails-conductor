# What an app is, so that its defaults fit. Every existing app keeps the behaviour it
# has, which is a Rails app's.
class AddAppTypeToApps < ActiveRecord::Migration[8.1]
  def change
    add_column :apps, :app_type, :string, null: false, default: "rails"
  end
end
