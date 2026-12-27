# Makes the route of a domain that was just saved. A deploy in progress goes first,
# and this looks again until it is over.
class DomainRouteJob < ApplicationJob
  queue_as :ops

  RETRY_IN = 20.seconds
  MAX_TRIES = 180 # an hour of deploys

  # domain: the one the first try was for. Another one that was saved since has a job of its
  # own, and that one's hour has not passed.
  def perform(app_id, tries = 0, dns_only: false, domain: nil)
    app = App.find_by(id: app_id)
    return unless app
    return DomainRoute.note_missing_dns(app) if dns_only

    domain = app.domain if tries.zero?
    result = DomainRoute.new(app).call
    return unless result.busy?
    return self.class.set(wait: RETRY_IN).perform_later(app_id, tries + 1, domain: domain) if tries < MAX_TRIES

    # A deploy that went through has routed it meanwhile.
    return unless app.route_status == "pending" && app.domain == domain

    app.record_route(status: "failed", detail: app.route_detail || "A deploy was still running after an hour. Save the domain again when it is over.")
  end
end
