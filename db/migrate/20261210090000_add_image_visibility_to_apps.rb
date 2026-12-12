class AddImageVisibilityToApps < ActiveRecord::Migration[8.0]
  # The registry's latest answer to "who can read this app's image?", recorded by
  # the deploy that asked (see ImageVisibilityGate): status, registry, repository,
  # detail and checked_at. Null until a deploy has asked. It is what lets the app
  # page show the verdict without a registry round trip on every render.
  def change
    add_column :apps, :image_visibility, :jsonb
  end
end
