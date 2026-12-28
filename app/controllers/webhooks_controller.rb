# Public endpoint SCM providers POST push events to. Auth is the per-app HMAC
# signature (verified against App#webhook_secret over the RAW body) — not a
# session — so it inherits from ActionController::Base, not ApplicationController.
#
# Flow: verify signature → app must have auto_deploy on → the pushed ref must
# match the app's branch → debounce (skip if a deploy is already running) →
# enqueue the same DeployAppJob the UI/MCP use. No new deploy path.
class WebhooksController < ActionController::Base
  skip_forgery_protection

  def receive
    app = App.find_by(id: params[:app_id])
    head(:not_found) and return unless app
    head(:unauthorized) and return unless valid_signature?(app)

    head(:ok) and return unless app.auto_deploy?
    # A self-managed app deploys ITSELF: kamal runs inside the container it is
    # replacing, gets killed before releasing the deploy lock, and strands it —
    # blocking every later deploy. Such an app must ship from CI (a clean control
    # machine) instead. Ack the push so the provider doesn't retry, and say why.
    if app.self_managed?
      Rails.logger.warn("[webhook] refusing in-product self-deploy for app=#{app.id} (#{app.name}); " \
                        "self-managed apps deploy from CI — see docs/learnings/deploy-lock-stranded-by-self-deploy.md")
      head(:ok) and return
    end
    head(:ok) and return unless ref_matches_branch?(app)
    # The app runs a published image: a push changes nothing it runs.
    head(:ok) and return if app.source_image.present?
    deployment, status = app.start_deployment!(commit_sha: params[:after].presence)
    head(:ok) and return if status == :already_running # debounce
    if status == :blocked
      # Preflight blocked (at-risk server / deploy hold): ack the webhook but do NOT
      # auto-deploy. The attempt is now a persisted Deployment (status "blocked")
      # carrying the commit + blockers, so the intent is durable/visible in history
      # rather than lost — the operator resolves the blocker then re-triggers.
      Rails.logger.warn("[webhook] auto-deploy blocked for app=#{app.id} (#{app.name}); " \
                        "recorded deployment=#{deployment&.id} commit=#{params[:after].presence || 'HEAD'}")
      head(:ok) and return
    end

    head :accepted
  end

  # A deploy that happened OUTSIDE Conductor (its own CI workflow) reports itself
  # here so it becomes a real Deployment row. Without this, an app deployed by CI
  # rather than through Conductor never records a deploy, so its dashboard row
  # reads stale forever — Conductor's own row is the standing example, "failed,
  # Jul 17" (Q-07-1, spec 08). This RECORDS a finished deploy; it does NOT trigger
  # one (no DeployAppJob), and it is authenticated by the same per-app HMAC as the
  # push webhook — a report is as trusted as a trigger, no more.
  def report_deployment
    app = App.find_by(id: params[:app_id])
    head(:not_found) and return unless app
    head(:unauthorized) and return unless valid_signature?(app)

    status = params[:status].to_s
    unless %w[succeeded failed].include?(status)
      render(json: { error: "status must be 'succeeded' or 'failed'" }, status: :unprocessable_entity) and return
    end

    deployment = app.deployments.create!(
      status: status, kind: "ci",
      # Stamp the form this shipped under, or the row is born "unknown runtime"
      # and can never be a rollback target.
      deploy_method: app.deploy_method, infra_revision: app.infra_revision,
      commit_sha: params[:commit_sha].presence,
      release_version: params[:release_version].presence,
      server: app.server, completed_at: Time.current,
      # Only trust a caller-supplied cause for a failure, and only a known one —
      # never let an external report invent a cause class.
      cause_class: (status == "failed" ? Deployment::CAUSE_CLASSES.find { |c| c == params[:cause_class] } : nil)
    )
    # Mirror the app-status side of a normal success so the older status column and
    # deployed_at agree with the new Deployment row (deploy_health reads the row).
    app.update!(status: "running", deployed_at: Time.current) if status == "succeeded"

    render json: { ok: true, deployment_id: deployment.id }, status: :created
  end

  private

  # GitHub: X-Hub-Signature-256: sha256=<hmac>. Compared over the raw body.
  def valid_signature?(app)
    return false if app.webhook_secret.blank?

    signature = request.headers["X-Hub-Signature-256"].to_s
    expected = "sha256=" + OpenSSL::HMAC.hexdigest("SHA256", app.webhook_secret, request.raw_post)
    ActiveSupport::SecurityUtils.secure_compare(expected, signature)
  end

  # GitHub push payload carries the full ref (refs/heads/<branch>). Compare to
  # the app's branch, defaulting to "main" like the deployers do.
  def ref_matches_branch?(app)
    ref = params.dig(:ref) || request.request_parameters["ref"]
    return true if ref.blank? # be lenient if a provider omits the ref

    branch = app.branch.presence || "main"
    ref == "refs/heads/#{branch}"
  end
end
