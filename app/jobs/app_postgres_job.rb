class AppPostgresJob < ApplicationJob
  queue_as :ops

  def perform(database_id)
    database = Database.find_by(id: database_id)
    return unless database&.app && database.status == "pending"

    AppPostgres.new(database.app).finish!(database)
  end
end
