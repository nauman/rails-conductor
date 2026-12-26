# Makes the route of a domain that was just saved. A deploy in progress goes first,
# and this looks again until it is over.
class DomainRouteJob < ApplicationJob
  queue_as :ops

  RETRY_IN = 20.seconds
  MAX_TRIES = 180 # an hour of deploys

  def perform(app_id, tries = 0, dns_only: false)
    app = App.find_by(id: app_id)
    return unless app
    return DomainRoute.note_missing_dns(app) if dns_only

    result = DomainRoute.new(app).call
    return unless result.busy?
    return self.class.set(wait: RETRY_IN).perform_later(app_id, tries + 1) if tries < MAX_TRIES

    # A deploy that went through has routed it meanwhile.
    return unless app.route_status == "pending"

    app.record_route(status: "failed", detail: "A deploy was still running after an hour. Save the domain again when it is over.")
  end
end
