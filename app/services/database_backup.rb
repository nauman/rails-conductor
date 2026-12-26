require "shellwords"

class DatabaseBackup
  # A real gzipped pg_dump — even of an empty schema — is well over this; an empty
  # gzip stream (what a failed dump leaves) is ~20 bytes. Below this = not a backup.
  MIN_DUMP_BYTES = 200

  attr_reader :backup, :error, :run

  # `run` is the BackupRun the dispatcher already created. Manual paths pass
  # nothing and get one here, so every attempt lands in history no matter how it
  # was triggered.
  def initialize(backup, run: nil, ssh: nil)
    @backup = backup
    @run = run
    @injected_ssh = ssh
  end

  def run!
    @run ||= backup.record_dispatch!(trigger: "manual")
    @run.start!
    # Stamps last_run_at as well — see Backup#begin_run!.
    backup.begin_run!

    unless backup.credential
      return fail_with("No credential configured")
    end

    # An object-store upload needs an S3 access key AND secret. A Cloudflare API
    # token is a credential too, but it carries no secret, and the upload then dies
    # at the very end with "Partial credentials found in env" after the whole dump.
    if uploads_to_object_store? && !backup.storage_keys?
      return fail_with("Credential #{backup.credential.name.inspect} has no S3 access key and secret " \
                       "(an API token alone cannot upload). Point this backup at a storage credential: " \
                       "conductor_database action=backup_config credential_id=<id>")
    end

    server = backup.server || backup.app&.server
    unless server&.ssh_configured?
      return fail_with("No server with SSH access")
    end

    ssh = @injected_ssh || SshConnection.new(server)

    # PREREQUISITE, CHECKED BEFORE ANY WORK.
    #
    # The upload needs the AWS CLI (R2 is S3-compatible; there is no R2 CLI).
    # This used to be discovered at the END — dump the database, gzip it, then
    # fail with `aws: command not found`, which is how otherapp's nightly backup
    # spent every night doing the expensive part and throwing it away. Check
    # first, install once if missing, and fail fast with something actionable.
    # A `local` backup keeps the dump on the server and never speaks S3, so it
    # must not require the CLI — nor install a package it will never use.
    prereq = uploads_to_object_store? ? BackupPrerequisites.new(server, ssh: ssh).ensure! : nil
    if prereq && !prereq.ok?
      return fail_with("Cannot upload from this server: #{prereq.detail}. " \
                       "Install it from the server page, or: conductor_server " \
                       "action=install_packages packages=awscli")
    end
    Rails.logger.info("[backup #{backup.id}] #{prereq.detail}") if prereq&.installed?

    # The object key identifies the APP (`<slug>/<slug>_<ts>.sql.gz`). It used to
    # be named after the bucket, so a shared bucket got thirteen apps' dumps under
    # one indistinguishable name — and same-second writes overwrote each other.
    filename = backup.object_key_for

    # The local dump path must stay FLAT: the key now contains a "/", and
    # `pg_dump > /tmp/<slug>/<slug>_….sql.gz` would fail on a directory that does
    # not exist. Only the remote key is foldered.
    #
    # Escaped everywhere it reaches a shell. Both halves are format-validated
    # (BUCKET_NAME, SAFE_PREFIX), but validation is one migration or one
    # `update_column` away from being bypassed — the six routes closed on 08-01
    # taught that either layer alone is a single mistake from being reopened.
    local_path = esc("/tmp/#{filename.tr('/', '_')}")

    # Run the pipeline under pipefail. EVERY dump is `pg_dump … | gzip > file`,
    # and without it the exit code is GZIP's, not pg_dump's: a dump that writes
    # 4 MB and then dies on a dropped connection exits 0, clears the 200-byte
    # floor, uploads, and records completed. A truncated backup passing as
    # healthy is worse than one that fails.
    #
    # `bash -o pipefail -c` rather than `set -o pipefail`, because the SSH exec
    # shell is /bin/sh, which on Debian/Ubuntu is dash and has no pipefail.
    pipeline = build_dump_command(ssh, local_path)
    unless pipeline
      return fail_with("No database found for #{backup.app&.name}: no running app container, no dedicated " \
                       "database container and no DATABASE_URL. If the app is stopped or keeps no data, " \
                       "pause this backup: conductor_database action=backup_config enabled=false")
    end
    dump_cmd = "bash -o pipefail -c #{esc(pipeline)}"
    leftover = local_path
    dump = ssh.execute_with_status(dump_cmd)
    unless dump[:success]
      return fail_with("Database dump failed: #{(dump[:stderr].presence || dump[:output]).to_s.strip[0, 200]}")
    end

    # Get file size
    ssh.execute("stat -f%z #{local_path} 2>/dev/null || stat -c%s #{local_path}")
    size_bytes = last_line(ssh).to_i

    # Refuse to record an empty/near-empty dump as a success. A failed pg_dump can
    # still leave a ~20-byte gzip (an empty stream), and a real dump — even of an
    # empty schema — is far larger. Recording that as "completed" is the exact
    # "reports success, protects nothing" trap, so fail loud instead.
    if size_bytes < MIN_DUMP_BYTES
      return fail_with("Dump produced only #{size_bytes} bytes — treating as a failed/empty backup, not recording success")
    end

    # Size proves bytes were written; it does not prove the archive is complete.
    # `gzip -t` reads the whole stream and rejects a truncated one — the failure
    # mode pipefail alone still misses when the writer dies mid-stream without a
    # non-zero status.
    unless ssh.execute_with_status("gzip -t #{local_path}")[:success]
      return fail_with("Dump is not a valid gzip archive — truncated or corrupt, not recording success")
    end

    # Upload to cloud storage
    unless upload_to_storage(ssh, local_path, filename)
      return fail_with("Upload failed: #{@error}")
    end

    # Cleanup. With no upload the file IS the backup.
    ssh.execute("rm -f #{local_path}") if uploads_to_object_store?
    leftover = nil

    run.complete!(size_bytes: size_bytes, object_key: filename, bucket_name: backup.bucket_name)
    backup.mark_completed!(size_bytes: size_bytes)

    # Enforce the retention window AFTER the new object is confirmed in the
    # bucket, never before: pruning first would delete an old backup on the
    # strength of a new one that might still fail to upload. A failure here is
    # logged, not raised — the backup itself succeeded, and reporting it as
    # failed because housekeeping stumbled would be a lie in the safer-sounding
    # direction.
    if uploads_to_object_store?
      prune = BackupRetention.new(backup, ssh: ssh).prune!
      if prune.ok?
        Rails.logger.info("[backup #{backup.id}] retention: deleted #{prune.deleted}, kept #{prune.kept}")
      else
        Rails.logger.warn("[backup #{backup.id}] retention skipped: #{prune.error}")
      end
    end

    true
  rescue => e
    fail_with("Unexpected error: #{e.message}")
  ensure
    # A run that failed after the dump must not leave the database in /tmp.
    discard(ssh, leftover) if leftover
  end

  private

  def discard(ssh, path)
    ssh.execute("rm -f #{path}")
  rescue StandardError => e
    Rails.logger.warn("[backup #{backup.id}] could not remove #{path}: #{e.message}")
  end

  def fail_with(message)
    @error = message
    run&.fail!(message)
    backup.update!(status: "failed", last_run_at: Time.current)
    backup.calculate_next_run if backup.enabled?
    Rails.logger.error "[Backup:#{backup.id}] #{message}"

    # Send notification
    AlertMailer.backup_failed(backup).deliver_later

    false
  end

  # ActiveRecord reports the app's real DSN however it's wired (DATABASE_URL,
  # database.yml, or credentials) — so an app can tell us its own connection even
  # when it exposes no DATABASE_URL env. Prints CONDUCTOR_DSN=<url> for us to parse.
  RAILS_DSN_PROBE =
    "bin/rails runner \"require %q(cgi); c=ActiveRecord::Base.connection_db_config.configuration_hash; " \
    "puts %q(CONDUCTOR_DSN=postgres://)+CGI.escape(c[:username].to_s)+%q(:)+CGI.escape(c[:password].to_s)+" \
    "%q(@)+c[:host].to_s+%q(:)+(c[:port]||5432).to_s+%q(/)+c[:database].to_s\"".freeze

  # The app's live DATABASE_URL, resolved most-authoritative first:
  #   1. Conductor's derived URL (dedicated DBs it manages), then
  #   2. the container's DATABASE_URL env (Conductor-managed apps set it), then
  #   3. ASK THE APP — older/unregistered apps (e.g. an older app) carry no derived URL
  #      and no DATABASE_URL env; they configure the DB via database.yml, but
  #      ActiveRecord still resolves the real connection, so the app reports it.
  def resolve_database_url(ssh)
    app = backup.app
    derived = app&.derived_database_url(server: backup.server || app&.server)
    return derived if derived.present?

    container = dump_source_container(app)
    # A native app has no container to be stopped; it keeps the host-env path.
    return nil unless container

    @app_container_running = app_container_running?(ssh, app, container)
    # A running container is the only authority on what it uses: when it cannot
    # say, the backup fails rather than guess from the stored value, which may be
    # a set_env not yet deployed. The stored value speaks only for a stopped app.
    return stored_database_url(app) unless @app_container_running

    live_database_url(ssh, container)
  end

  # Stopped means NO container answers to ANY of the app's identities, not just
  # the first one dump_source_container tries: an adopted kamal app can run under
  # its normalised service label.
  def app_container_running?(ssh, app, container)
    probes = [ container ]
    if app.kamal?
      probes += app.kamal_service_candidates.map { |svc| "$(docker ps -q --filter label=service=#{esc(svc)} | head -1)" }
    end
    probes.any? do |probe|
      ssh.execute("echo #{probe}")
      last_line(ssh).match?(CONTAINER_ID)
    end
  end

  def live_database_url(ssh, container)
    ssh.execute("docker exec #{container} printenv DATABASE_URL")
    env_url = last_line(ssh)
    return env_url if env_url.start_with?("postgres")

    ssh.execute("docker exec #{container} #{RAILS_DSN_PROBE}")
    ssh.output.to_s[/CONDUCTOR_DSN=(\S+)/, 1]
  end

  # A DATABASE_URL stored in Conductor: the app's own word for where its data is
  # while it is stopped and no container can be asked.
  def stored_database_url(app)
    stored = app&.env_hash&.dig("DATABASE_URL").to_s.strip
    stored.start_with?("postgres") ? stored : nil
  end

  # Build the dump command, most-reliable source first:
  #   1. DEDICATED DB CONTAINER (<slug>-db) — the best source: it has the exact
  #      server-version pg_dump (no client-too-old refusal, incl. pg18), local
  #      access, and runs even when the APP is stopped. pg_dumpall captures every
  #      database + roles. Superuser is POSTGRES_USER, or `postgres` when the image
  #      left it unset (e.g. the pgvector image).
  #   2. SHARED-cluster apps (no dedicated container) — resolve the app's DSN and
  #      run a version-matched pg_dump on the app's docker network.
  # A failed dump can still leave an empty gzip, so run! rejects anything under
  # MIN_DUMP_BYTES.
  def build_dump_command(ssh, output_path)
    app = backup.app

    # EXPLICIT CONFIGURATION BEATS THE NAME HEURISTIC.
    #
    # `dedicated_db_container` matches purely on `<slug>-db`. That is a guess,
    # and intellecta.co is the case that proves it can be wrong: an abandoned,
    # EMPTY `intellectaco-db` container sat on the box from a half-finished
    # migration while the live app ran on the host with its data in host
    # postgres. The guess matched, the dump succeeded, and it protected nothing.
    #
    # An env_file is an operator saying, in as many words, where the data is. A
    # heuristic must never override that.
    if backup.env_file.present?
      return %(. #{esc(backup.env_file)} && pg_dump "$DATABASE_URL" | gzip > #{output_path})
    end

    if (db = dedicated_db_container(ssh, app))
      # pg_dumpall takes what is there, so on its own it would call a server that has
      # lost the app's database a good backup.
      main = recorded_database(app)&.name
      return %(docker exec #{esc(db)} sh -c 'user="${POSTGRES_USER:-postgres}"; ) +
             %(psql -U "$user" -d "$1" -qAtc "select 1" >/dev/null && pg_dumpall -U "$user"' _ #{esc(main)} | gzip > #{output_path}) if main

      return %(docker exec #{esc(db)} sh -c 'pg_dumpall -U "${POSTGRES_USER:-postgres}"' | gzip > #{output_path})
    end

    url = resolve_database_url(ssh)
    net = app&.deploy_network
    # Only when the app cannot name its own database (stopped, no derived URL):
    # its kamal postgres accessory. Never before the DSN, because an app that
    # moved databases can leave its old accessory running, and dumping that would
    # report success while protecting none of the current data.
    # And only for a STOPPED app: a running one whose DSN could not be read
    # fails rather than guess.
    accessory = url.blank? && !@app_container_running ? accessory_db_container(ssh, app) : nil
    if accessory
      %(docker exec #{esc(accessory)} sh -c 'pg_dumpall -U "${POSTGRES_USER:-postgres}"' | gzip > #{output_path})
    elsif url.present? && net.present?
      "docker run --rm --network #{esc(net)} #{esc(PostgresContainerClient::DEFAULT_IMAGE)} pg_dump #{esc(url)} | gzip > #{output_path}"
    elsif url.present?
      "pg_dump #{esc(url)} | gzip > #{output_path}"
    elsif backup.env_file.present?
      # Host app with a per-app env file (Hatchbox: /home/deploy/<app>/.asdf-vars).
      # There is no container to exec into and no DATABASE_URL in a
      # non-interactive SSH session, so source the file first. Without this,
      # intellecta.co's backup fell through to the branch below, dumped an empty
      # variable, and Conductor instead picked up an abandoned container.
      %(. #{esc(backup.env_file)} && pg_dump "$DATABASE_URL" | gzip > #{output_path})
    elsif app&.kamal? || app&.deploy_method == "docker"
      # A containerised app's data is never in the HOST's postgres. Falling through
      # to the host socket dumped whatever answered there: on a box with a host
      # postgres it failed as `role "deploy" does not exist`, and with a matching
      # role it would have "succeeded" with another app's data. nil = no source.
      nil
    else
      # Last resort (native/host app): DATABASE_URL from the host env.
      %(pg_dump "$DATABASE_URL" | gzip > #{output_path})
    end
  end

  # The app's dedicated DB container name if one is actually running on the box,
  # else nil. Where Conductor recorded one, it is that or none: a <slug>-db next to it
  # is an older copy, and a dump of that would hide that the real one is down.
  def dedicated_db_container(ssh, app)
    return nil unless app

    running_container(ssh, [ recorded_database(app)&.database_cluster&.container_name || "#{app.slug}-db" ])
  end

  # The database Conductor made for the app, if that is the one it uses: a URL the
  # operator set says the data is somewhere else.
  def recorded_database(app)
    server = backup.server || app.server
    app.dedicated_database(server: server) if app.derived_database_url(server: server)
  end

  # A kamal app's own postgres ACCESSORY: kamal names it `<service>-<accessory>`,
  # so `<service>-db` or `<service>-postgres`. It keeps running while the app is
  # stopped, which is when the app container cannot be asked for its DATABASE_URL.
  # The EXACT service name only: the separator-stripped candidate of `my-app`
  # is `myapp`, which can be another app on the same box.
  def accessory_db_container(ssh, app)
    return nil unless app&.kamal? && app.kamal_service.present?
    svc = app.kamal_service
    running_container(ssh, [ "#{svc}-db", "#{svc}-postgres" ] - [ "#{app.slug}-db" ])
  end

  def running_container(ssh, names)
    names.find do |name|
      ssh.execute("docker ps -q -f name=^#{esc(name)}$")
      last_line(ssh).match?(CONTAINER_ID)
    end
  end

  CONTAINER_ID = /\A\S+\z/

  # The answer, without what the server's shell says before it. SshConnection#execute
  # returns both, and a locale warning read as a size failed good backups ("0 bytes")
  # and, read as a container, claimed one was running.
  def last_line(ssh) = ssh.output.to_s.lines.last.to_s.strip

  # A shell expression resolving to the app's running container id, or nil for a
  # native app. Kamal containers are per-release (found by label); non-kamal
  # docker apps have the fixed name conductor-<slug>.
  # FIND THE CONTAINER BY LABEL, NEVER BY NAME.
  #
  # The docker branch used to return the fixed name `conductor-<slug>`, and that is
  # how a verified backup silently stopped backing anything up. The app moved onto
  # the ADR 0004 stable resource names on an ordinary deploy, the fixed name matched
  # nothing, `docker exec` found no container, DATABASE_URL resolved to nil, and
  # pg_dump fell back to a local unix socket that does not exist:
  #
  #   pg_dump: error: connection to server on socket "…/.s.PGSQL.5432" failed
  #
  # It had passed a real restore verification five days earlier. The backup did not
  # break; the app moved out from under it, and three nights failed before anyone
  # asked why. The kamal branch never had this problem because it has always
  # resolved by label — this makes the docker branch behave the same way.
  #
  # Identity is ASSIGNED (ADR 0004): `app-<id>` survives a rename, a redeploy, and a
  # change of naming scheme. A derived name survives none of them.
  #
  # The old name stays as a FALLBACK for containers that predate the labels, chosen
  # only when the label matches nothing — a backup that cannot find its container
  # must exhaust every way of looking before it dumps nothing.
  def dump_source_container(app)
    return nil unless app

    if app.kamal?
      svc = esc(app.kamal_service_candidates.first.to_s)
      "$(docker ps -q --filter label=service=#{svc} --filter label=role=web | head -1)"
    elsif app.deploy_method == "docker"
      by_label = "docker ps -q --filter label=service=#{esc(app.resource_key)} --filter label=role=web | head -1"
      by_name  = "docker ps -q --filter name=^#{esc(app.container_name)}$ | head -1"
      "$(c=$(#{by_label}); [ -n \"$c\" ] || c=$(#{by_name}); echo \"$c\")"
    end
  end

  def esc(value) = Shellwords.escape(value.to_s)

  # Credential material is operator-supplied and reaches the shell as env
  # assignments; an unescaped key containing a space or a quote breaks the
  # command apart. Escaped for the same reason as the bucket name.
  def credential_env(vendor, cred)
    [
      "AWS_ACCESS_KEY_ID=#{esc(cred.api_key)}",
      "AWS_SECRET_ACCESS_KEY=#{esc(cred.api_secret)}",
      "AWS_DEFAULT_REGION=#{esc(vendor.region(cred))}"
    ]
  end

  # `ssh.execute` returns the command OUTPUT, not its exit status, so
  # `execute(cmd) ? true : fail` only ever caught an unreachable box. A failed
  # upload returns its error text — a non-empty String, therefore truthy — and
  # every backup in the fleet was recorded as uploaded while the bucket stayed
  # empty. The dump was real, the local copy was then deleted, and the row said
  # "completed" with a size. Check the exit code.
  # "local" keeps the dump on the server: no CLI needed, nothing to upload, and
  # no bucket to prune.
  def uploads_to_object_store? = backup.provider != "local"

  def upload_to_storage(ssh, local_path, filename)
    return true if backup.provider == "local" # nothing to upload — keep the file

    vendor = BackupVendors[backup.provider]
    return fail_upload("Unsupported provider: #{backup.provider}") unless vendor

    res = ssh.execute_with_status(s3_upload_command(vendor, local_path, filename))
    unless res[:success]
      return fail_upload((res[:stderr].presence || res[:output]).to_s.strip[0, 200])
    end

    confirm_uploaded(ssh, vendor, filename)
  end

  # Exit 0 is the command's opinion. Ask the bucket instead: the object must be
  # listed, with a non-zero size. This is the same discipline the 0-byte dump
  # guard applies one step earlier — an upload that "succeeded" and stored
  # nothing is not a backup.
  def confirm_uploaded(ssh, vendor, filename)
    res = ssh.execute_with_status(s3_head_command(vendor, filename))
    return fail_upload("uploaded object not found in bucket: #{filename}") unless res[:success]

    size = res[:output].to_s.split(/\s+/).find { |t| t.match?(/\A\d+\z/) }.to_i
    return fail_upload("uploaded object #{filename} is #{size} bytes in the bucket") if size < MIN_DUMP_BYTES

    true
  end

  def s3_head_command(vendor, filename)
    cred = backup.credential
    env = credential_env(vendor, cred)
    cmd = [ "aws", "s3", "ls", esc("s3://#{backup.bucket_name}/#{filename}") ]
    cmd += [ "--endpoint-url", esc(vendor.endpoint(cred)) ] if vendor.endpoint(cred).present?
    "#{env.join(' ')} #{cmd.join(' ')}"
  end

  # One uniform `aws s3 cp` for every S3-compatible vendor. The vendor registry
  # supplies the endpoint + region; the credential supplies the keys. A custom
  # endpoint is added only when the vendor needs one (AWS S3 uses the default).
  def s3_upload_command(vendor, local_path, filename)
    cred = backup.credential
    env = credential_env(vendor, cred)
    cmd = [ "aws", "s3", "cp", local_path, esc("s3://#{backup.bucket_name}/#{filename}") ]
    cmd += [ "--endpoint-url", esc(vendor.endpoint(cred)) ] if vendor.endpoint(cred).present?
    "#{env.join(' ')} #{cmd.join(' ')}"
  end

  def fail_upload(message)
    @error = message
    false
  end
end
