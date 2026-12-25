# Runs PrepareServer off the request cycle: it installs Docker, which takes minutes.
# Each step is stored as it finishes, so the page and an agent can follow it.
class PrepareServerJob < ApplicationJob
  queue_as :ops

  def perform(server_id)
    server = Server.find_by(id: server_id)
    return unless server

    result = PrepareServer.new(server, progress: ->(steps) { record(server, "running", steps) }).call
    record(server, result.ok? ? "succeeded" : "failed", result.steps, result.error)
  rescue StandardError => e
    record(server, "failed", server.prepare_steps, "stopped: #{e.message}") if server
  end

  private

  def record(server, status, steps, error = nil)
    server.update!(last_prepare_status: status, last_prepare_at: Time.current,
                   last_prepare_log: { steps: steps, error: error }.compact)
  end
end
