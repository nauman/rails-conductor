require "shellwords"

# A dump, rebuilt in a Postgres of its own that is thrown away afterwards.
#
# Used to prove a backup (BackupRestoreVerifier) and as the first half of bringing one
# back (BackupRestorer). A dump of an app's Postgres is pg_dumpall output, with CREATE
# DATABASE and roles in it, so it is never fed to a Postgres that holds live data.
class ScratchRestore
  READY_ATTEMPTS = 30

  attr_reader :last_error, :token

  # token: names the container and the file. Unique per attempt, so two that work on the
  # same dump never remove each other's.
  def initialize(backup, run, ssh:, token:)
    @backup = backup
    @run = run
    @ssh = ssh
    @token = token
    @server = backup.server || backup.app&.server
  end

  def download
    vendor = BackupVendors[@backup.provider]
    cred = @backup.credential
    return false if vendor.nil? || cred.nil?

    # It is a whole database, in a folder every user of the server can read.
    check(StorageCommand.new(@ssh, vendor, cred)
                        .run("s3", "cp", "s3://#{@backup.bucket_name}/#{@run.object_key}", dump_path, private_files: true))
  end

  # Read the archive end-to-end before restoring: a truncated gzip is not a
  # backup, and finding out from a table count afterwards is guesswork.
  def intact? = ok?("gzip -t #{esc(dump_path)}")

  def start
    @started = ok?("docker run -d --name #{esc(token)} -e POSTGRES_PASSWORD=verify #{esc(image)} >/dev/null")
    return false unless @started

    # Over TCP: the server that initialises the data directory answers on the socket only,
    # and stops again.
    ok?(
      "for i in $(seq 1 #{READY_ATTEMPTS}); do " \
      "docker exec #{esc(token)} pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1 && exit 0; sleep 1; done; exit 1"
    )
  end

  # ON_ERROR_STOP stays OFF: a pg_dumpall carries role grants a fresh container
  # may reject, and those are not what is being tested — psql returns 0 through
  # such soft errors, which is what we want.
  #
  # But the pipeline runs under pipefail and its status is NOT discarded. The
  # previous `|| true` threw away the one signal that matters: gunzip failing on
  # a TRUNCATED archive. That let a half-downloaded dump restore a schema with
  # no data and still be recorded `verified`.
  #
  # strict: for a dump that is about to replace live data. psql goes on after an error, and
  # one in a table's data leaves that table empty. So any error is a failure then, but the
  # one that this Postgres and the dump both have a superuser of the same name. grep says 1
  # for "none", and more for "I could not look".
  def load(strict: false)
    res = @ssh.execute_with_status("bash -o pipefail -c " + esc(<<~SH.squish))
      gunzip -c #{dump_path} | docker exec -i #{esc(token)} psql -U postgres -q 2>&1 >/dev/null |
      { grep -E '(ERROR|FATAL|PANIC): ' || [ $? = 1 ]; } | { grep -Ev '#{SAME_ROLE}' || [ $? = 1 ]; } | sed -n 1,3p
    SH
    return false unless check(res)

    @last_error = res[:stdout].to_s.strip.truncate(300).presence if strict
    !strict || @last_error.nil?
  end

  SAME_ROLE = 'ERROR: +role "[^"]+" already exists$'.freeze

  # Memoised: it is asked for every count, and a second SSH round-trip to
  # re-answer the same question is pure cost.
  def database
    return @database if defined?(@database)

    names = query(nil, "select datname from pg_database " \
                              "where datname not in ('postgres','template0','template1') order by oid").split

    # A dump of the whole server can hold several. The app's own is the one that has to
    # be there: its cache coming back proves nothing about its data. A dump of one
    # database names none, and lands in `postgres`. One from before this database was
    # made is of an earlier one, whose name nobody has to know: it is judged by what it
    # holds. One that is called like a cache or a queue comes last, and what Rails keeps in
    # those is not counted (NO_DATA).
    app = @backup.app
    expected = app&.dedicated_database(server: @server) if app&.derived_database_url(server: @server)
    if expected && @run.created_at < expected.created_at && names.exclude?(expected.name)
      companions, names = names.partition { |name| name.end_with?(*Database::RAILS_COMPANIONS.map { |suffix| "_#{suffix}" }) }
      @maybe_companion = names.empty? && companions.any?
      names += companions
      expected = nil
    end
    @database = (names.any? && expected&.name) || names.first || "postgres"
  end

  # The tables of a Rails cache, queue or cable database, which are nobody's data.
  NO_DATA = "^(solid_(cache|queue|cable)_.*|schema_migrations|ar_internal_metadata)$".freeze

  def tables
    name = database
    sql = "select count(*) from information_schema.tables where table_schema='public'"
    sql += " and table_name !~ '#{NO_DATA}'" if @maybe_companion
    query(name, sql).to_i
  end

  # Best-effort: a table count proves schema, a row count proves data. Nil
  # rather than zero when it cannot be measured, so "unknown" never reads as "empty".
  def rows
    out = query(database, "select coalesce(sum(n_live_tup),0) from pg_stat_user_tables")
    out.match?(/\A\d+\z/) ? out.to_i : nil
  end

  # Only a container we actually started may be torn down: `docker rm -f` on a name we
  # never created would delete someone else's that happened to match. The file is ours by
  # construction, because its name carries the token.
  # force: an earlier process started it, under a token only this attempt has.
  # -v: the image keeps its data in a volume without a name, which would stay on the server
  # with a whole copy of the database in it.
  def discard(force: false)
    @ssh.execute_with_status("docker rm -f -v #{esc(token)} >/dev/null 2>&1 || true") if @started || force
    @ssh.execute_with_status("rm -f #{esc(dump_path)}")
  end

  def dump_path = "/tmp/#{token}.sql.gz"

  private

  # A postgres at least as new as the one that produced the dump. Restoring a
  # pg18 dump with a pg16 server fails, so the source container's own image is
  # the safest choice when the app has a dedicated DB.
  def image
    app = @backup.app
    recorded = app&.dedicated_database(server: @server)&.database_cluster&.container_name
    [ recorded, ("#{app.slug}-db" if app) ].compact.uniq.each do |container|
      out = capture("docker inspect --format '{{.Config.Image}}' #{esc(container)} 2>/dev/null")
      return out.strip if out.to_s.strip.present?
    end
    PostgresContainerClient::DEFAULT_IMAGE
  end

  def query(database, sql)
    into = "-d #{esc(database)} " if database
    capture("docker exec #{esc(token)} psql -U postgres #{into}-tAc #{esc(sql)}").strip
  end

  def ok?(command) = check(@ssh.execute_with_status(command))

  def check(res)
    @last_error = (res[:stderr].presence || res[:output]).to_s.strip[0, 160] unless res[:success]
    res[:success]
  end

  def capture(command)
    res = @ssh.execute_with_status(command)
    res[:success] ? res[:output].to_s : ""
  end

  def esc(value) = Shellwords.escape(value.to_s)
end
