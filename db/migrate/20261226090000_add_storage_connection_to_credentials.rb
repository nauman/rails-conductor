class AddStorageConnectionToCredentials < ActiveRecord::Migration[8.1]
  def change
    add_column :credentials, :storage_vendor, :string
    add_column :credentials, :bucket_name, :string
    add_column :credentials, :jurisdiction, :string
  end
end
