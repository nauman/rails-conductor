require "base64"
require "shellwords"

# Runs one program inside an app's RUNNING container, whatever the app is written in.
# RemoteRailsRunner does the same for Rails; this one assumes nothing about the image,
# not even a shell.
#
# The program and its arguments are a list. Each is quoted for the server's shell, which
# hands them to `docker exec` untouched: nothing in them runs on the server.
#
# Two steps over SSH. The first lists the running containers and Ruby picks one by its
# labels. The second runs the program in exactly that container, by id, so a deploy in
# between ends in an error and not in another container.
class RemoteAppCommand
  # Bytes of output sent back. The rest is thrown away on the server, so a command that
  # prints without end cannot fill Conductor's memory.
  MAX_OUTPUT = 16_000
  # The most of the time limit that finding the container may use.
  LOOKUP_BUDGET = 20
  # What the server prints before its answer. A login banner comes before these.
  LISTED = "__CONDUCTOR_CONTAINERS__"
  STARTED = "__CONDUCTOR_OUTPUT__"
  # After the last of the output. Without it some output did not arrive, even when the
  # exit status did: the two come separately.
  ENDED = "__CONDUCTOR_END__"
  # The server lacks what it takes to send the output back; nothing ran. Said in words of
  # its own, because a program may end with any exit code.
  REFUSED = "__CONDUCTOR_NOT_STARTED__"
  # How SshConnection says that it gave up before there was a session to send anything in.
  NO_SESSION = "Connection timed out: no SSH session in time"

  Container = Struct.new(:id, :service, :role, :revision, :destination)
  CONTAINER_ID = /\A\h{64}\z/

  # status is one of AppCommandRun::STATUSES, as a symbol.
  Result = Struct.new(:status, :output, :exit_code, :truncated, :error, :container, keyword_init: true) do
    def ok? = status == :succeeded
  end

  def initialize(app, ssh: nil, mask: nil)
    @app = app
    @ssh = ssh || SshConnection.new(app.server)
    @mask = mask || AppSecretMask.for(app)
  end

  # `timeout:` is for both steps. Past it Conductor stops waiting; the program goes on.
  def run(argv, timeout:)
    started = monotonic_now
    container, problem = find_container([ LOOKUP_BUDGET, timeout ].min)
    return problem if problem

    left = [ timeout - (monotonic_now - started), 1 ].max
    read(@ssh.execute_with_status(exec_command(container.id, argv), timeout: left), container)
  end

  private

  def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # ---- which container ----------------------------------------------------

  # As JSON, because a label is whatever the image's author wrote: a line break in one
  # must not read as another container.
  def find_container(timeout)
    labels = %w[service role conductor.infra_revision destination].map { |label| %({{json (.Label "#{label}")}}) }
    format = "[#{[ '{{json .ID}}', *labels ].join(',')}]"
    reply = @ssh.execute_with_status("echo #{LISTED}; docker ps --no-trunc --format #{Shellwords.escape(format)}", timeout: timeout)
    unless reply[:success]
      return nil, outcome(:not_started, error: reply[:error].presence || reply[:stderr].presence || "The server did not answer in time.")
    end

    _, listed, containers = reply[:stdout].to_s.partition("#{LISTED}\n")
    return nil, outcome(:not_started, error: "The server's list of containers did not arrive.") if listed.empty?

    choose(containers.lines.map { |line| Container.new(*JSON.parse(line)) })
  rescue JSON::ParserError, ArgumentError
    [ nil, outcome(:not_started, error: "The server's list of containers could not be read.") ]
  end

  # Docker lists the newest first, and that order is kept: while two releases overlap,
  # the new one is asked.
  def choose(running)
    mine = running.select { |container| belongs?(container) && current?(container) }
    web = mine.select { |container| container.role == "web" }
    mine = web if web.any?
    return nil, outcome(:no_container) if mine.empty?

    if mine.map(&:destination).uniq.many?
      return nil, outcome(:ambiguous, error: "#{@app.name} runs here in more than one environment (#{mine.map { |c| c.destination.presence || 'none' }.uniq.to_sentence}), so Conductor cannot tell which one is meant.")
    end

    container = mine.first
    if (other = also_claimed_by(container.service))
      return nil, outcome(:ambiguous, error: "#{other.name} can have containers with the label service=#{container.service} too, so Conductor cannot tell whose this is.")
    end
    return nil, outcome(:not_started, error: "The server gave a container id that is not one.") unless container.id.to_s.match?(CONTAINER_ID)
    [ container, nil ]
  end

  # By label only. The container name follows the app's name, which another app may have had.
  # Kamal gives every container of an app a role, and none to an accessory: another app's
  # database can carry a service label that looks like this app's name.
  def belongs?(container)
    return true if container.service == @app.resource_key

    @app.kamal? && container.role.present? && @app.kamal_service_candidates.include?(container.service)
  end

  # A container from before the app changed form runs old code. One without the label was
  # started by something else, such as Compose, and says nothing about it.
  def current?(container) = container.revision.blank? || container.revision == @app.infra_revision.to_s

  # An app that moved to another server, or that Kamal no longer deploys, may have left a
  # container here. So every app of the organization counts, by any label it can have had.
  def also_claimed_by(service)
    App.where(server_id: @app.server_id).or(App.where(organization_id: @app.organization_id)).where.not(id: @app.id)
       .find { |app| [ app.resource_key, *app.kamal_service_candidates ].include?(service) }
  end

  # ---- the command --------------------------------------------------------

  # A POSIX sh script. The pipeline's exit status would be that of its last part, so the
  # program's own comes back through descriptor 3, and the output leaves through 4.
  # Encoded, because SSH delivers pieces that may end inside a character.
  def exec_command(container_id, argv)
    program = [ "docker", "exec", container_id, *argv ].map { |part| Shellwords.escape(part) }.join(" ")
    <<~SH
      for t in head cat base64; do command -v "$t" >/dev/null 2>&1 || { echo "#{REFUSED}$t is not installed on the server"; exit 1; }; done
      printf '%s' #{STARTED}
      exec 4>&1
      status=$( { { #{program} 2>&1 3>&- 4>&-; echo $? >&3; } | { head -c #{MAX_OUTPUT + 1}; cat >/dev/null; } 3>&- 4>&- | base64 >&4 3>&-; } 3>&1 )
      printf '%s' #{ENDED}
      exit "${status:-1}"
    SH
  end

  def read(reply, container)
    before, started, encoded = reply[:stdout].to_s.partition(STARTED)
    answer = { container: container.id, **(started.present? ? output(encoded) : {}) }

    if reply[:timed_out] then outcome(:timed_out, **answer)
    elsif reply[:error].to_s.start_with?(NO_SESSION) then outcome(:not_started, error: reply[:error], **answer)
    elsif reply[:error].present? || reply[:exit_code].nil? then outcome(:unknown, error: reply[:error], **answer)
    elsif started.empty?
      # Only the server's own refusal proves that nothing ran. Otherwise the marker may
      # have been lost on the way, and the program's output with it.
      _, refused, why = before.partition(REFUSED)
      refused.present? ? outcome(:not_started, error: why.strip, **answer) : outcome(:unknown, error: reply[:stderr].presence, **answer)
    else outcome(reply[:exit_code].zero? ? :succeeded : :failed, exit_code: reply[:exit_code], **answer)
    end
  end

  # The cut first, then the hiding, which is told about the cut: a secret across it is
  # hidden as far as it can be seen. Output that stopped arriving is cut somewhere too.
  def output(reply)
    encoded, ended, = reply.partition(ENDED)
    bytes = encoded.unpack1("m")
    truncated = ended.empty? || bytes.bytesize > MAX_OUTPUT
    { output: @mask.mask(bytes.byteslice(0, MAX_OUTPUT), cut: truncated), truncated: truncated }
  end

  def outcome(status, output: "", truncated: false, error: nil, **rest)
    Result.new(status: status, output: output, truncated: truncated, error: error && @mask.mask(error), **rest)
  end
end
