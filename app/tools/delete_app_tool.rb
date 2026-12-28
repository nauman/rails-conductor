require "shellwords"

# Removes Conductor's RECORD of an app: a trial that never worked, a duplicate that
# holds a name. It stops nothing and deletes nothing on a server, so it refuses while
# something of the app's is still there — with the record gone, nobody would know whose
# that container was.
class DeleteAppTool
  include ActorScoped

  DEFINITION = {
    name: "delete_app",
    description: "Delete an app's record, with its settings and deploy history. Refuses while the app has a container on its server. Without confirm it only says what would go.",
    input_schema: {
      type: "object",
      properties: {
        app_id:   { type: "integer", description: "App id (or use app_name)" },
        app_name: { type: "string",  description: "App name (or use app_id)" },
        confirm:  { type: "boolean", description: "Required to delete" }
      },
      required: []
    }
  }.freeze

  STILL_WORKING = 2.hours

  def initialize(user:)
    @user = user
  end

  def call(input)
    app = find_app(input)
    return Result.fail("App not found: #{input['app_id'] || input['app_name']}") unless app
    return Result.fail("#{app.name} is Conductor itself.") if app.self_managed?
    last_deploy = app.deployments.maximum(:id)
    return Result.fail("#{app.name} has a deploy in progress. Let it finish first.") if app.deployments.in_progress.exists?
    # Cancelling frees the app for another deploy; the worker may still be at it, and
    # would start its container after the record is gone.
    if app.deployments.where(status: "cancelled", updated_at: STILL_WORKING.ago..).exists?
      return Result.fail("#{app.name} had a deploy cancelled less than #{STILL_WORKING.inspect} ago, and it may still be running on the server. Try again later.")
    end
    if (reason = still_needed(app) || still_on_a_server(app))
      return Result.fail(reason)
    end

    report = {
      app_id: app.id, app: app.name, slug: app.slug, server: app.server&.name,
      env_variables: EnvVariable.where(app_id: app.id).count, deployments: app.deployments.count,
      _organization: app.organization
    }
    unless input["confirm"] == true
      return Result.ok(report.merge(deleted: false, message: "Nothing was deleted. confirm: true deletes this record, its #{report[:env_variables]} environment variables and #{report[:deployments]} deploys from Conductor. It cannot be undone."))
    end
    # A deployment takes this lock before it is written, so none can begin between the
    # look at the server and the deletion without being seen here.
    refusal = app.with_lock do
      next "#{app.name} was deployed while Conductor looked at its server, so nothing was deleted." if app.deployments.maximum(:id) != last_deploy

      app.errors.full_messages.to_sentence.presence || "#{app.name} could not be deleted" unless app.destroy
    end
    return Result.fail(refusal) if refusal

    Result.ok(report.merge(deleted: true, message: "#{app.name} was deleted from Conductor. Nothing on a server was changed."))
  end

  private

  # What the database would refuse to lose with the app: work that still runs, and history.
  KEPT_WITH_THE_APP = {
    "CronJob" => "scheduled jobs", "Backup" => "backup schedules", "BackupRestore" => "restores", "StorageBucket" => "storage buckets",
    "AppTransfer" => "moves between servers", "Decommission" => "retirement reports"
  }.freeze

  def still_needed(app)
    kept = KEPT_WITH_THE_APP.filter_map { |model, label| label if model.constantize.exists?(app_id: app.id) }
    "#{app.name} has #{kept.to_sentence} on record, so it is kept. Remove those that can be removed first." if kept.any?
  end

  # nil when there is nothing of this app's on any server it has had.
  def still_on_a_server(app)
    if app.native? && app.ever_deployed?
      return "#{app.name} was deployed as a service, and Conductor cannot tell whether it still runs. Its record is kept."
    end

    former = app.infra_revisions.filter_map { |revision| revision.changes_made["server_id"]&.first }
    Server.where(id: [ app.server_id, *former ].compact).each do |server|
      found = containers_on(server, app)
      return "Conductor could not look for #{app.name}'s containers on #{server.name}, so nothing was deleted." if found.nil?
      next if found.zero?

      return "#{app.name} still has #{found} #{'container'.pluralize(found)} on #{server.name}. Remove #{found == 1 ? 'it' : 'them'} first; its volumes stay."
    end
    nil
  end

  # How many, its database's among them; nil when nobody can tell.
  def containers_on(server, app)
    return (0 unless app.ever_deployed?) unless server.ssh_configured?

    # -a: a stopped container still holds the app's name and its data.
    labels = ([ app.resource_key ] + app.kamal_service_candidates).uniq.map { |key| "label=service=#{key}" }
    names = [ app.container_name, *app.dedicated_db_container_candidates ].uniq.map { |name| "name=^/#{name}$" }
    looks = (labels + names).map { |filter| "docker ps -aq -f #{Shellwords.escape(filter)}" }
    # And all of them, for a release that something else started without a label.
    looks << "docker ps -a --format '{{.ID}}|{{.Names}}|{{.Image}}'"
    res = SshConnection.new(server).execute_with_status(looks.join(" && "))
    return unless res[:success]

    detector = ReleaseDriftDetector.new(app, ssh: :unused)
    res[:stdout].to_s.split("\n").filter_map do |line|
      id, name, image = line.strip.split("|", 3)
      id if id.present? && (name.nil? || detector.looks_like_ours?(name, image))
    end.uniq.size
  end
end
