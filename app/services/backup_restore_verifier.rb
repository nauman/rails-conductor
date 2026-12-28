# Proves a backup can actually be restored.
#
# Every backup in the fleet read `never_tested` — ten green schedules and zero
# evidence any of them could be brought back. The 0-byte guard catches an empty
# dump; nothing caught a dump that uploads cleanly and will not restore. "We
# take backups" is a claim; "we restored last night's dump into a clean postgres
# and it came back with 187 tables" is a guarantee.
#
# **It never touches a live database.** The dump is restored into a THROWAWAY
# postgres container that this class creates and destroys. That is not merely
# safer than restoring into the real cluster — it is a stronger test, because it
# proves the dump can rebuild from nothing rather than layering onto a schema
# that already exists.
#
# It matters especially here because a dedicated-DB backup is `pg_dumpall`,
# which carries CREATE DATABASE statements: piping that into the live cluster
# could overwrite production. An isolated container makes that impossible rather
# than merely discouraged.
#
# Fails closed. Anything it cannot prove is `failed`, never `verified`.
class BackupRestoreVerifier
  # The restored cluster must contain at least this many tables to count. A
  # restore that "succeeds" into an empty database is the same trap as a 0-byte
  # dump reporting success.
  MIN_TABLES = 1

  Result = Struct.new(:status, :tables, :rows, :detail, keyword_init: true)

  def initialize(backup, ssh: nil)
    @backup = backup
    @server = backup.server || backup.app&.server
    @ssh = ssh || (@server && SshConnection.new(@server))
  end

  def verify!
    run = @backup.runs.verifiable.recent.first
    return skip("no completed backup with a recorded object key to verify") if run.nil?
    return fail!("no server with SSH access") if @ssh.nil?
    return fail!("no credential configured") if @backup.credential.nil?

    @run = run
    @scratch = ScratchRestore.new(@backup, run, ssh: @ssh, token: "conductor-verify-#{run.id}-#{SecureRandom.hex(4)}")

    perform_verification
  rescue StandardError => e
    fail!("verification error: #{e.message}")
  ensure
    @scratch&.discard
  end

  private

  attr_reader :backup, :run, :scratch

  def perform_verification
    return fail!("download failed: #{scratch.last_error}") unless scratch.download
    return fail!("downloaded archive is truncated or corrupt: #{scratch.last_error}") unless scratch.intact?
    return fail!("could not start a throwaway postgres: #{scratch.last_error}") unless scratch.start
    return fail!("restore failed: #{scratch.last_error}") unless scratch.load

    tables = scratch.tables
    return fail!("restore produced no tables — the dump is not a usable backup") if tables < MIN_TABLES

    pass(tables, scratch.rows)
  end

  # --- outcomes ------------------------------------------------------------

  def pass(tables, rows)
    note = "restored #{run.object_key} into a clean postgres: #{tables} tables" \
           "#{rows ? ", ~#{rows} rows" : ''}"
    backup.record_restore_success!(note: note)
    Result.new(status: "verified", tables: tables, rows: rows, detail: note)
  end

  # Demotes `status` too — see Backup#record_restore_failure!. A dump that
  # cannot restore is not a completed backup, and the row must not say it is.
  def fail!(detail)
    backup.record_restore_failure!(detail)
    Rails.logger.error("[RestoreVerify:#{backup.id}] #{detail}")
    Result.new(status: "failed", detail: detail)
  end

  # Nothing was tested, so nothing is claimed — `never_tested` stands.
  def skip(detail)
    Result.new(status: "skipped", detail: detail)
  end
end
