# Verifies a succeeded deployment out of band (see DeploymentVerifier). It makes
# an SSH round-trip and HTTP calls, so it never sits inside the deploy itself —
# and a verification that cannot run must never turn a shipped release red.
class DeploymentVerificationJob < ApplicationJob
  queue_as :default

  def perform(deployment_id)
    deployment = Deployment.find_by(id: deployment_id)
    return unless deployment&.succeeded?

    DeploymentVerifier.new(deployment).verify!
  end
end
