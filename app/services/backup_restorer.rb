# Brings a dump back into the app's own database.
#
#   1. rebuild the dump in a throwaway Postgres on the server, and look at it
#   2. copy the app's database from there into a NEW database in the app's Postgres
#   3. switch the two in one transaction, keeping the old one under another name
#   4. restart the app, which runs the migrations a new release brought since the dump
#
# Until step 3 the live database is only read for its size. A failure at any point before
# it leaves the app exactly as it was, and after it the old data is one switch away.
#
# Only for a Postgres Conductor made for this one app. In a shared one, or one somewhere
# else, it does not know what else depends on the database.
class BackupRestorer
  class Failed < StandardError; end

  # Free space asked for before anything is written. The dump is rebuilt twice (throwaway,
  # then beside the live one), and filling the disk would stop the live database. The margin
  # is for the log Postgres writes meanwhile, a gigabyte before it starts to reuse it.
  COMPRESSION = 8
  MARGIN = 1500.megabytes

  # Why this app's backups cannot be brought back with a button, or nil.
  def self.refusal(app)
    return "This backup is not of an app." if app.nil?
    return "#{app.name} has no server with SSH access." unless app.server&.ssh_configured?
    return "Verify that #{app.server.name} is yours first, on its page." unless app.server.ownership_verified?
    if app.derived_database_url.blank? || app.dedicated_database.nil?
      return "#{app.name} does not use a database Conductor made for it, so Conductor cannot replace it."
    end

    nil
  end

  # Why not this moment, or nil.
  def self.busy(app)
    BackupRestore.reap_stale
    return "A restore of #{app.name} is already running." if BackupRestore.active.exists?(app: app)
    return "#{app.name} is being deployed. Wait for that to finish." if app.deployments.in_progress.any?
    return "A backup of #{app.name} is being made. Wait for that to finish." if app.backups.any?(&:being_made?)

    nil
  end

  def self.start!(run, user:)
    app = run.backup.app
    problem = refusal(app)
    raise Failed, problem if problem

    # Under the app's lock, as the start of a backup is (Backup#begin_run!).
    restore = app.with_lock do
      problem = busy(app)
      raise Failed, problem if problem
      raise Failed, "That dump is not one that can be restored." unless restorable(run.backup).include?(run)

      BackupRestore.create!(organization: app.organization, app: app, backup: run.backup, backup_run: run,
                            database: app.dedicated_database, user: user)
    end
    BackupRestoreJob.perform_later(restore.id)
    restore
  rescue ActiveRecord::RecordNotUnique
    raise Failed, "A restore of #{app.name} is already running."
  end

  # A dump from before this database was made is of some other one, with other roles.
  def self.restorable(backup)
    database = backup.app&.dedicated_database
    return [] unless database

    backup.restorable_runs.select { |run| run.dispatched_at > database.created_at }
  end

  def initialize(restore, ssh: nil, client: nil, scratch: nil)
    @restore = restore
    @app = restore.app
    @database = restore.database
    @ssh = ssh || SshConnection.new(@app.server)
    @client = client || PostgresClusterClient.new(@database.database_cluster, ssh_connection: @ssh)
    @scratch = scratch || ScratchRestore.new(restore.backup, restore.backup_run, ssh: @ssh, token: "conductor-restore-#{restore.id}")
  end

  def run!
    check_space
    tables = rebuild
    copy(tables)
    switch
    @restore.finish("completed", "#{helpers.pluralize(tables, 'table')} restored. The database it replaced is kept as #{@restore.previous_database}.")
    restart_app
  rescue Failed, PostgresClusterClient::Error => e
    fail_with(e.message)
  rescue StandardError => e
    Rails.logger.error("[Restore:#{@restore.id}] #{e.class}: #{e.message}")
    fail_with("#{e.class}: #{e.message.truncate(200)}")
  ensure
    clean_up
  end

  # The kept copy becomes the app's database, and the one in use is kept in its place, so
  # this can be undone in turn. Any kept copy will do, not only the last: after two wrong
  # restores the first copy is the one with the data.
  def switch_to_copy!
    claim(:switching) do
      copy = @restore.previous_database
      aside = @restore.aside_name
      begin
        @client.swap_databases(current: @database.name, incoming: copy, aside: aside)
      rescue PostgresClusterClient::Error
        # An error does not say whether the switch was made. Postgres does.
        raise unless find_copy == aside
      end
      @restore.finish(@restore.status_with(aside), "Switched to the kept copy. What it replaced is kept as #{aside}.",
                      previous_database: aside)
    end
    restart_app
  end

  # What an interrupted attempt left on the server. A finished switch renamed its new
  # database, so nothing in use has this name.
  def sweep!
    @scratch.discard(force: true)
    @client.drop_copy(@restore.incoming_name)
    @restore.update!(previous_database: find_copy) if @restore.previous_database
  end

  # shown: the copy somebody was asked about (BackupRestore#kept_copy). When it turns out that
  # another one is kept, this could be the only one with the data they mean to keep.
  def delete_copy!(shown = @restore.kept_copy)
    claim(:deleting) do |status|
      kept = @restore.previous_database
      unless @restore.kept_copy == shown
        raise Failed, "The databases were switched since you saw this page, and the kept copy is now #{kept}. Nothing was " \
                      "deleted. Check the app's data before you decide which one can go."
      end

      @client.drop_copy(kept)
      @restore.finish(status, @restore.detail, previous_database: nil)
    end
  end

  private

  # One change to the app's databases at a time, also of two clicks on the same button. What
  # is kept is asked of Postgres and not of the record: an answer lost earlier can have left
  # the wrong one of its two names there.
  def claim(step)
    status = @app.with_lock do
      @restore.reload
      raise Failed, "There is no kept copy." unless @restore.switchable?
      problem = self.class.busy(@app)
      raise Failed, problem if problem

      @restore.status.tap { @restore.at_step(BackupRestore::QUICK_STEPS.fetch(step)) }
    end
    begin
      @restore.previous_database = find_copy
      if @restore.previous_database.nil?
        # The switch that would have made it never happened, and nobody could be asked then.
        @client.drop_copy(@restore.incoming_name)
        raise Failed, "There is no kept copy on the server any more."
      end

      status = @restore.status_with(@restore.previous_database) unless status == "failed"
      yield status
    rescue StandardError => e
      @restore.finish(status, @restore.detail)
      raise if e.is_a?(Failed)

      raise Failed, "This did not work: #{e.message.truncate(200)}. Reload the page and check the app before you try again."
    end
  end

  # The copy this attempt keeps, by the name it has now. Both at once cannot be: a switch
  # gives the one it brings in the name of the database in use.
  def find_copy = (@client.database_names & @restore.kept_names).first

  def check_space
    @restore.at_step("checking the server")
    used, free = @client.sizes(@database.name)
    raise Failed, "Could not read how much disk space the server has left." if free.nil?

    needed = (2 * [ used, @restore.backup_run.size_bytes.to_i * COMPRESSION ].max) + MARGIN
    return if free >= needed

    raise Failed, "The server needs about #{helpers.number_to_human_size(needed)} of free disk space for this and has " \
                  "#{helpers.number_to_human_size(free)}. Nothing was changed."
  end

  def rebuild
    @restore.at_step("downloading the backup")
    raise Failed, "The backup could not be downloaded: #{@scratch.last_error}" unless @scratch.download
    raise Failed, "The downloaded backup is damaged: #{@scratch.last_error}" unless @scratch.intact?

    @restore.at_step("rebuilding it in an empty Postgres")
    raise Failed, "An empty Postgres could not be started: #{@scratch.last_error}" unless @scratch.start
    raise Failed, "The backup does not load: #{@scratch.last_error}" unless @scratch.load(strict: true)
    raise Failed, "The backup does not hold #{@database.name}, only #{@scratch.database}." unless @scratch.database == @database.name

    @scratch.tables.tap { |count| raise Failed, "The backup holds no tables." unless count.positive? }
  end

  def copy(tables)
    @restore.at_step("copying it next to the live database")
    @client.create_copy(@restore.incoming_name, owner: @database.username)
    @copy_made = true
    @client.copy_from(@scratch.token, source: @database.name, target: @restore.incoming_name)
    copied = @client.table_count(@restore.incoming_name)
    raise Failed, "Only #{copied} of #{tables} tables arrived." unless copied == tables

    @client.analyze(@restore.incoming_name)
  end

  # The name is recorded first: if the answer is lost, somebody still knows where the old
  # data is.
  def switch
    aside = nil
    raise Failed, "#{@app.name} started a deploy meanwhile. Try again when it is done." if @app.deployments.in_progress.any?

    aside = @restore.aside_name
    @restore.update!(step: BackupRestore::QUICK_STEPS[:switching], previous_database: aside)
    @client.swap_databases(current: @database.name, incoming: @restore.incoming_name, aside: aside)
  rescue StandardError => e
    raise if aside.nil?

    settle_switch(e, aside)
  end

  # An error does not say whether the switch was made. Postgres does.
  def settle_switch(error, aside)
    names = begin
      @client.database_names
    rescue StandardError
      @copy_made = false # nobody knows which one it is now, so neither is dropped
      raise Failed, "The connection was lost while switching databases, and the server does not answer now. The app has either " \
                    "its old database or the restored one; the other is kept beside it. Check the app's data."
    end
    return if names.include?(aside)

    @restore.update!(previous_database: nil)
    raise error
  end

  def restart_app = (RestartAppJob.perform_later(@app.id) if @app.status == "running")

  def fail_with(message)
    note = @restore.previous_database.blank? ? " The live database was not changed." : ""
    @restore.finish("failed", "#{message.to_s.squish.delete_suffix('.')}.#{note unless message.include?('Nothing was changed')}")
  end

  def clean_up
    @scratch.discard
    @client.drop_copy(@restore.incoming_name) if @copy_made && @restore.status == "failed"
  rescue StandardError => e
    Rails.logger.warn("[Restore:#{@restore.id}] cleanup: #{e.message}")
  end

  def helpers = ActionController::Base.helpers
end
