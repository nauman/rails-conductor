class DeploymentLogTool
  include ActorScoped

  DEFINITION = {
    name: 'deployment_log',
    description: "Read a deployment's status and log output. Pass deployment_id, or app_id/app_name to get its latest deployment. Use to watch a deploy triggered via deploy_app.",
    input_schema: {
      type: 'object',
      properties: {
        deployment_id: { type: 'integer', description: 'Deployment id' },
        app_id:        { type: 'integer', description: "App id — returns the app's latest deployment" },
        app_name:      { type: 'string',  description: "App name — returns the app's latest deployment" },
        tail:          { type: 'integer', description: 'Return only the last N log lines (default: all)' }
      },
      required: []
    }
  }.freeze

  def initialize(user:)
    @user = user
  end

  def call(input)
    deployment = find_deployment(input)
    return Result.fail("Deployment not found. Provide deployment_id, app_id, or app_name.") unless deployment

    log = deployment.log.to_s
    if (n = input["tail"]).present?
      log = log.lines.last(n.to_i).join
    end
    app = deployment.app
    runbook = app&.runbook_summary

    Result.ok(deployment.numbering.merge({
      app:           app&.name,
      status:        deployment.status,
      commit_sha:    deployment.commit_sha,
      # The actionable failure reason (last ERROR: line), so a failed deploy is
      # self-explanatory without scanning the whole log. Nil unless failed.
      failure_reason: deployment.failure_reason,
      started_at:    deployment.started_at,
      completed_at:  deployment.completed_at,
      log:           log,
      # The pre-swap migration's command, image, exit code and scrubbed output —
      # nil when the app has no migrate_command (the default gate is in the log).
      migration:     deployment.migration,
      # Post-deploy proof: running sha, cache-busted health, registry privacy.
      # Pending until the verification job has run for a succeeded deploy.
      verification:  deployment.verification || (deployment.succeeded? ? { "passed" => nil, "status" => "pending" } : nil),
      # Surface the app's deploy runbook + checklist so the agent watching a
      # deploy can follow the app-specific steps.
      runbook:       runbook && runbook[:runbook],
      checklist:     runbook ? runbook[:checklist] : [],
      _organization: app&.organization || app&.server&.organization
    }))
  end

  private

  def find_deployment(input)
    if input["deployment_id"].present?
      visible_deployments.find_by(id: input["deployment_id"])
    elsif (app = find_app(input))
      app.deployments.order(created_at: :desc).first
    end
  end
end
