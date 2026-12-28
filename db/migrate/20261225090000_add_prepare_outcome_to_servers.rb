# The outcome of "Prepare this server" (PrepareServerJob), so the page and an agent
# can follow a run and see the step it stopped at.
class AddPrepareOutcomeToServers < ActiveRecord::Migration[8.0]
  def change
    add_column :servers, :last_prepare_status, :string
    add_column :servers, :last_prepare_at, :datetime
    add_column :servers, :last_prepare_log, :jsonb
  end
end
