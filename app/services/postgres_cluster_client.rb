require "shellwords"
require "base64"

# Runs admin SQL on a Postgres cluster over SSH via `docker exec … psql`,
# mirroring CaddyClient's SSH-over-server pattern. Used to create/drop a
# per-app database + role on a shared cluster.
class PostgresClusterClient
  class Error < StandardError; end

  IDENTIFIER = /\A[a-z_][a-z0-9_]*\z/

  attr_reader :cluster

  def initialize(cluster, ssh_connection: nil)
    @cluster = cluster
    @ssh = ssh_connection || SshConnection.new(cluster.server)
  end

  # companions: more databases for the same role. adopt: finish what an earlier try
  # left half done instead of failing on it. Only for a Postgres that serves this one
  # app, where whatever carries these names is the app's own; nothing is ever dropped.
  def create_database(name:, username:, password:, companions: [], adopt: false)
    names = [ name, *companions ]
    names.each { |each_name| validate_identifier!(each_name) }
    validate_identifier!(username, role: true)

    if adopt && exists?("pg_roles", "rolname", username)
      exec_sql("ALTER ROLE #{username} LOGIN PASSWORD #{sql_quote(password)} CREATEDB")
    else
      exec_sql("CREATE ROLE #{username} LOGIN PASSWORD #{sql_quote(password)} CREATEDB")
    end
    names.each do |each_name|
      next if adopt && exists?("pg_database", "datname", each_name)

      exec_sql("CREATE DATABASE #{each_name} OWNER #{username}")
    end

    { "name" => name, "username" => username, "action" => "created" }
  end

  def drop_database(name:, username:, companions: [])
    # SHAPE ONLY, DELIBERATELY. Shape is injection safety and always applies; the
    # rest is creation POLICY, and applying it here would make a database that
    # already exists undroppable through Conductor the moment the policy changed —
    # while the caller went on to delete the row that tracked it.
    [ name, username, *companions ].each { |value| validate_shape!(value) }

    # The companions first: the record that names them stays until all are gone.
    [ *companions, name ].each { |each_name| exec_sql("DROP DATABASE IF EXISTS #{each_name}") }
    exec_sql("DROP ROLE IF EXISTS #{username}")

    { "name" => name, "username" => username, "action" => "dropped" }
  end

  # --- bringing a backup back (BackupRestorer) ----------------------------

  def create_copy(name, owner:)
    [ name, owner ].each { |value| validate_shape!(value) }
    exec_sql("CREATE DATABASE #{name} OWNER #{owner}")
  end

  def drop_copy(name)
    validate_shape!(name)
    exec_sql("DROP DATABASE IF EXISTS #{name}")
  end

  # `incoming` becomes `current`, and what was `current` is kept as `aside`.
  #
  # One transaction: whatever happens to this command, the app has one of the two. RENAME
  # locks out new connections and waits for the ones just ended, so an app that connects
  # again in between makes it fail, not half happen, and it is tried again. `aside` takes
  # no connections, which also keeps it out of pg_dumpall, and so out of later backups.
  SWAP_ATTEMPTS = 5

  def swap_databases(current:, incoming:, aside:)
    [ current, incoming, aside ].each { |value| validate_shape!(value) }
    attempts = 0
    begin
      attempts += 1
      exec_sql(<<~SQL)
        BEGIN;
        SELECT pg_terminate_backend(pid) FROM pg_stat_activity
          WHERE datname IN ('#{current}', '#{incoming}') AND pid <> pg_backend_pid();
        ALTER DATABASE #{current} RENAME TO #{aside};
        ALTER DATABASE #{incoming} RENAME TO #{current};
        ALTER DATABASE #{current} WITH ALLOW_CONNECTIONS true;
        ALTER DATABASE #{aside} WITH ALLOW_CONNECTIONS false;
        COMMIT;
      SQL
    rescue Error => e
      retry if e.message.include?("being accessed by other users") && attempts < SWAP_ATTEMPTS
      raise
    end
  end

  def database_names = exec_sql("SELECT datname FROM pg_database").split

  def table_count(database)
    exec_sql("SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public'", database: database).to_i
  end

  def analyze(database) = exec_sql("ANALYZE", database: database)

  # Bytes taken by what a dump of the server holds with this database in it, and bytes free
  # where Postgres keeps its files. A kept copy takes no connections, and is in no dump.
  def sizes(database)
    validate_shape!(database)
    used = exec_sql("SELECT sum(pg_database_size(oid)) FROM pg_database WHERE datallowconn OR datname = '#{database}'").to_i
    result = @ssh.execute_with_status("docker exec #{Shellwords.escape(cluster.container_name)} sh -c 'df -Pk \"$PGDATA\"'")
    free = result[:output].to_s.lines.last.to_s.split[3]
    [ used, (free.to_i * 1024 if result[:success] && free.to_s.match?(/\A\d+\z/)) ]
  end

  # One database out of a throwaway Postgres into a new one here. All of it or an error.
  def copy_from(container, source:, target:)
    [ source, target ].each { |value| validate_shape!(value) }
    from = "docker exec #{Shellwords.escape(container)} pg_dump -U postgres #{source}"
    into = "docker exec -i -e PGPASSWORD=#{Shellwords.escape(cluster.admin_password.to_s)} " \
           "#{Shellwords.escape(cluster.container_name)} psql -U #{Shellwords.escape(cluster.admin_username)} " \
           "-d #{target} -v ON_ERROR_STOP=1 -q --single-transaction"
    result = @ssh.execute_with_status("bash -o pipefail -c #{Shellwords.escape("#{from} | #{into} >/dev/null")}")
    return if result[:success]

    raise Error, (result[:stderr].presence || @ssh.error.presence || "copying the restored database failed").to_s.strip.truncate(300)
  end

  private

  def exists?(catalog, column, value)
    exec_sql("SELECT 1 FROM #{catalog} WHERE #{column} = #{sql_quote(value)}").strip == "1"
  end

  def exec_sql(sql, database: "postgres")
    result = @ssh.execute_with_status(build_command(sql, database))
    return result[:stdout].to_s if result[:success]

    raise Error, (@ssh.error.presence || result[:stderr].presence || "psql command failed")
  end

  # Pipe the SQL to psql via base64 so no shell quoting of the SQL is needed
  # (survives Net::SSH's `bash -c` wrapping).
  def build_command(sql, database)
    validate_shape!(database)
    "echo #{Base64.strict_encode64(sql)} | base64 --decode | docker exec -i " \
      "-e PGPASSWORD=#{Shellwords.escape(cluster.admin_password.to_s)} " \
      "#{Shellwords.escape(cluster.container_name)} " \
      "psql -U #{Shellwords.escape(cluster.admin_username)} -d #{database} -v ON_ERROR_STOP=1 -tA"
  end

  # SQL string literal (doubles single quotes).
  def sql_quote(value)
    "'" + value.to_s.gsub("'", "''") + "'"
  end

  MAX_IDENTIFIER_BYTES = 63

  # Two different questions, and an earlier version answered them with one list.
  #
  # UNUSABLE: the name cannot be created, ever — postgres owns it. This is small and
  # knowable, so it is a denylist.
  #
  # RESERVED WORDS: would need quoting to survive interpolation. `users`, `admin` and
  # `root` are NOT in either set — they are perfectly legal identifiers, and rejecting
  # them refused legitimate names in the name of safety.
  UNUSABLE_IDENTIFIERS = %w[postgres template0 template1 public].freeze
  # The PostgreSQL reserved list, including the type/function-name reserved words —
  # an earlier hand-written version omitted `join`, `like`, `is`, `full`, `left`,
  # `right`, `natural`, `cross`, `binary`, `authorization`, `similar`, `tablesample`
  # and the `current_catalog`/`system_user` family, all of which passed validation
  # and then failed as interpolated SQL. Guessing at this list is how it was wrong;
  # it is transcribed, not recalled.
  RESERVED_WORDS = %w[
    all analyse analyze and any array as asc asymmetric authorization binary both
    case cast check collate collation column concurrently constraint create cross
    current_catalog current_date current_role current_schema current_time
    current_timestamp current_user default deferrable desc distinct do else end
    except false fetch for foreign freeze from full grant group having ilike in
    initially inner intersect into is isnull join lateral leading left like limit
    localtime localtimestamp natural not notnull null offset on only or order outer
    overlaps placing primary references returning right select session_user similar
    some symmetric system_user table tablesample then to trailing true union unique
    user using variadic verbose when where window with
  ].freeze

  # Shape is injection safety: it applies to every path, including deletion.
  def validate_shape!(value)
    return if value.to_s.match?(IDENTIFIER)

    raise Error, "Invalid SQL identifier: #{value.inspect}"
  end

  # Creation policy. A caller-supplied name — from the MCP tool or the UI — never
  # passes through App's derivation, so this is the only check standing between it
  # and interpolated SQL.
  # `role:` matters. The admin check is about the ROLE namespace — CREATE ROLE
  # conductor collides with the role that already exists — but a DATABASE called
  # `conductor` is legal and collides with nothing. Applying the check to both
  # refused a legal name for a conflict that only exists on one side.
  def validate_identifier!(value, role: false)
    validate_shape!(value)
    lowered = value.to_s.downcase

    if value.to_s.bytesize > MAX_IDENTIFIER_BYTES
      raise Error, "SQL identifier exceeds postgres's #{MAX_IDENTIFIER_BYTES}-byte limit " \
                   "and would be silently truncated: #{value.inspect}"
    end

    raise Error, "#{value.inspect} is owned by postgres and cannot be created" if UNUSABLE_IDENTIFIERS.include?(lowered)
    raise Error, "#{value.inspect} is a reserved SQL word and would need quoting" if RESERVED_WORDS.include?(lowered)

    return unless role && lowered == cluster.admin_username.to_s.downcase

    raise Error, "#{value.inspect} is already the cluster's admin role"
  end
end
