class AddDetailAndCompanionsToDatabases < ActiveRecord::Migration[8.1]
  def change
    # Why setting it up failed, for the person looking at the app.
    add_column :databases, :detail, :string
    # The suffixes of the databases created next to this one ("cache", "queue"...).
    add_column :databases, :companions, :string, array: true, null: false, default: []
  end
end
