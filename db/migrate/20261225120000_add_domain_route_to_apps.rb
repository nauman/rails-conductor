# What the edge was last told about an app's domain. All NULL for apps whose route
# Conductor has not made this way, which is every existing one.
class AddDomainRouteToApps < ActiveRecord::Migration[8.1]
  def change
    add_column :apps, :routed_domain, :string
    add_column :apps, :route_status, :string
    add_column :apps, :route_detail, :text
    add_column :apps, :route_checked_at, :datetime
  end
end
