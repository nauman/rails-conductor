# Verifies a succeeded deployment out of band (see DeploymentVerifier). It makes
# an SSH round-trip and HTTP calls, so it never sits inside the deploy itself —
# and a verification that cannot run must never turn a shipped release red.
class DeploymentVerificationJob < ApplicationJob
  queue_as :default

  def perform(deployment_id)
    deployment = Deployment.find_by(id: deployment_id)
    return unless deployment&.succeeded?
    # Only the CURRENT release is verified. A delayed job for an older deploy would
    # compare the newer running sha with its own, report a mismatch, and untick
    # the step the current release earned.
    return unless deployment.app.deployments.successful.order(:created_at, :id).last&.id == deployment.id

    DeploymentVerifier.new(deployment).verify!
  end
end
