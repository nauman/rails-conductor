require "open3"
require "shellwords"
require "tmpdir"

# A server with Docker and object storage, for running what Conductor renders for real:
# `docker` here starts, enters and removes actual Postgres servers, and `aws s3 cp` copies
# from a folder. Every command goes through /bin/sh, as it does over SSH.
class PostgresHost
  BIN = begin
    dir = Open3.capture2("pg_config", "--bindir").first.strip
    dir if %w[initdb pg_ctl pg_dumpall psql].all? { |tool| File.executable?(File.join(dir, tool)) }
  rescue SystemCallError
    nil
  end

  DOCKER = <<~'SH'.freeze
    #!/bin/sh
    # HOST_DIR/<container>/{data,sock}. On macOS, Postgres does not start without a locale.
    export LC_ALL=C
    verb=$1; shift
    case "$verb" in
      run)
        while [ "$1" != "--name" ]; do shift; done
        dir="$HOST_DIR/$2"; mkdir -p "$dir/sock" "$HOST_DIR/volumes/$2" # the image's own, without a name
        cp -R "$FRESH/${NEW_SUPERUSER:-postgres}" "$dir/data" || exit 1
        "$PG_BIN/pg_ctl" -D "$dir/data" -w -l "$dir/log" -o "-c listen_addresses='' -c fsync=off -k $dir/sock" start >/dev/null 2>&1 ;;
      exec)
        while :; do case "$1" in -i) shift ;; -e) export "$2"; shift 2 ;; *) break ;; esac; done
        dir="$HOST_DIR/$1"; shift
        [ "$1" != pg_isready ] || set -- pg_isready -U postgres # these servers have a socket only
        [ -d "$dir" ] || { echo "No such container" >&2; exit 1; }
        PGHOST="$dir/sock" PGDATA="$dir/data" PATH="$PG_BIN:$PATH" exec "$@" ;;
      rm)
        for name; do :; done
        case " $* " in *" -v "*) rm -rf "$HOST_DIR/volumes/$name" ;; esac
        dir="$HOST_DIR/$name"; [ -d "$dir" ] && "$PG_BIN/pg_ctl" -D "$dir/data" -m immediate stop >/dev/null 2>&1; rm -rf "$dir" ;;
      inspect) echo postgres:test ;;
    esac
  SH
  AWS = "#!/bin/sh\ncp \"$BUCKET/${3#s3://}\" \"$4\"\n".freeze

  # Empty data folders, made once per test run and copied from there.
  def self.fresh
    @fresh ||= Dir.mktmpdir("pgh-fresh", "/tmp").tap do |dir|
      Minitest.after_run { FileUtils.remove_entry(dir) }
      %w[postgres conductor].map do |superuser|
        Thread.new do
          _, err, status = Open3.capture3("#{BIN}/initdb", "-D", "#{dir}/#{superuser}", "-U", superuser, "-A", "trust",
                                          "-E", "UTF8", "--no-locale", "--no-sync", "--wal-segsize=1")
          raise err unless status.success?
        end
      end.each(&:join)
    end
  end

  attr_reader :dir, :commands, :error
  attr_accessor :before

  def initialize
    @dir = Dir.mktmpdir("pgh", "/tmp") # a socket path has room for about 100 characters
    @commands = []
    { "docker" => DOCKER, "aws" => AWS }.each do |name, body|
      File.write("#{dir}/#{name}", body)
      File.chmod(0o755, "#{dir}/#{name}")
    end
  end

  def execute_with_status(command, input: nil)
    before&.call(command)
    commands << command
    sh(command, input: input)
  end

  def volumes = Dir.children("#{dir}/volumes").sort

  def sh(command, input: nil, **env)
    out, err, status = Open3.capture3(
      { "PATH" => "#{dir}:#{ENV['PATH']}", "HOST_DIR" => dir, "PG_BIN" => BIN, "BUCKET" => "#{dir}/bucket", "FRESH" => self.class.fresh, "PGHOST" => nil,
        "PGPORT" => nil, "PGUSER" => nil, "PGDATABASE" => nil }.merge(env.transform_keys(&:to_s)), "/bin/sh", "-c", command, stdin_data: input.to_s
    )
    @error = status.success? ? nil : err
    { success: status.success?, stdout: out, stderr: err, output: out.presence || err }
  end

  # Keep a stopped server's data as a starting point for others: start(..., superuser: name).
  def save_as(container, name)
    sh("$PG_BIN/pg_ctl -D #{dir}/#{container}/data -m fast -w stop && cp -R #{dir}/#{container}/data #{self.class.fresh}/#{name}")
  end

  def start(container, superuser:) = sh("docker run -d --name #{container}", NEW_SUPERUSER: superuser)

  def sql(container, database, statement, user: "conductor")
    result = sh("docker exec #{container} psql -U #{user} -d #{database} -v ON_ERROR_STOP=1 -tAc #{Shellwords.escape(statement)}")
    raise result[:stderr] unless result[:success]

    result[:stdout].strip
  end

  def containers = Dir.children(dir).select { |name| File.directory?("#{dir}/#{name}/data") }

  def close
    containers.each { |name| sh("docker rm #{name} #{name}") }
    FileUtils.remove_entry(dir)
  end
end
