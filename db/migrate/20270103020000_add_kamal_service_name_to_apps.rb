# The service name Kamal itself reported at the last deploy. Only an app whose own
# repository names the service needs it (App#kamal_service_candidates guesses).
class AddKamalServiceNameToApps < ActiveRecord::Migration[8.1]
  def change
    add_column :apps, :kamal_service_name, :string
  end
end
