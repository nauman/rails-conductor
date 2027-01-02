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
  # After the last container. A list without it may lack the one that shows a doubt.
  LIST_ENDED = "__CONDUCTOR_CONTAINERS_END__"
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

  # The service labels an app's containers can have, the surest first. Labels only: the
  # container's name follows the app's name, which another app may have had.
  # A Kamal config that Conductor wrote says the app's own service name. One from the app's
  # repository may say any: the last deploy noted it, and until then there are only guesses.
  def self.service_names(app)
    return [ app.resource_key ] unless app.kamal?
    return [ app.kamal_service ] if app.self_describing?

    app.kamal_service_name.present? ? [ app.kamal_service_name ] : app.kamal_service_candidates
  end

  # Every label a container of this app can have, in any form the app has had.
  def self.claimed_names(app)
    return [ app.resource_key, *app.kamal_service_candidates ] if app.kamal_service_name.blank?

    [ app.resource_key, app.kamal_service, app.kamal_service_name ]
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

    return outcome(:not_started, error: "#{@app.name} was moved or changed while its container was looked up. Try again.") if changed?
    left = timeout - (monotonic_now - started)
    return outcome(:not_started, error: "Finding the container took all the time there was.") unless left.positive?

    read(@ssh.execute_with_status(exec_command(container.id, argv), timeout: left), container)
  end

  private

  # The container was looked for on the server, and by the labels, that the app had then.
  def changed?
    form = %i[server_id deploy_method infra_revision slug self_describing kamal_service_name]
    App.where(id: @app.id).pick(*form) != form.map { |name| @app.public_send(name) }
  end

  def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # ---- which container ----------------------------------------------------

  # As JSON, because a label is whatever the image's author wrote: a line break in one
  # must not read as another container.
  def find_container(timeout)
    labels = %w[service role conductor.infra_revision destination].map { |label| %({{json (.Label "#{label}")}}) }
    format = "[#{[ '{{json .ID}}', *labels ].join(',')}]"
    reply = @ssh.execute_with_status("echo #{LISTED}; docker ps --no-trunc --format #{Shellwords.escape(format)} && echo #{LIST_ENDED}", timeout: timeout)
    unless reply[:success]
      return nil, outcome(:not_started, error: reply[:error].presence || reply[:stderr].presence || "The server did not answer in time.", cut: reply[:error].blank?)
    end

    *containers, last = reply[:stdout].to_s.partition("#{LISTED}\n").last.lines(chomp: true)
    return nil, outcome(:not_started, error: "The server's list of containers did not arrive whole.") unless last == LIST_ENDED

    choose(containers.map { |line| Container.new(*JSON.parse(line)) })
  rescue JSON::ParserError, ArgumentError
    [ nil, outcome(:not_started, error: "The server's list of containers could not be read.") ]
  end

  # Docker lists the newest first, and that order is kept: while two releases overlap,
  # the new one is asked.
  def choose(running)
    current = running.select { |container| current?(container) }
    mine = self.class.service_names(@app).lazy.map { |name| current.select { |container| container.service == name && app_container?(container) } }.find(&:any?)
    return nil, outcome(:no_container) unless mine

    if (doubt = doubt_about(mine))
      return nil, outcome(:ambiguous, error: doubt)
    end

    container = mine.find { |one| one.role == "web" } || mine.first
    if (other = also_claimed_by(container.service))
      return nil, outcome(:ambiguous, error: "#{other.name} can have containers with the label service=#{container.service} too, so Conductor cannot tell whose this is.")
    end
    return nil, outcome(:not_started, error: "The server gave a container id that is not one.") unless container.id.to_s.match?(CONTAINER_ID)
    [ container, nil ]
  end

  # Kamal gives every container of an app a role, and none to an accessory: another app's
  # database can carry a service label that looks like this app's name.
  def app_container?(container) = !@app.kamal? || container.role.present?

  # Why it is not clear which of these is meant, or nil.
  def doubt_about(containers)
    environments = containers.map { |container| container.destination.to_s }.uniq
    if environments.many?
      return "#{@app.name} runs here in more than one environment (#{environments.map { |name| name.presence || 'none' }.to_sentence}), so Conductor cannot tell which one is meant."
    end
    unless expected_environments.include?(environments.first)
      return "Only the environment #{environments.first.presence || 'none'} of #{@app.name} runs here, and Conductor deploys #{expected_environments.first.presence || 'none'}."
    end

    roles = containers.map(&:role).uniq
    "#{@app.name} has no web container here and several others (#{roles.to_sentence}), so Conductor cannot tell which one is meant." if roles.many? && roles.exclude?("web")
  end

  # What Conductor deploys: a Kamal config it wrote has an environment, one from the app's
  # repository is used without. For docker the label says nothing that Conductor set.
  def expected_environments
    return [ KamalConfig::DESTINATION, "" ] unless @app.kamal?

    [ @app.self_describing? ? KamalConfig::DESTINATION : "" ]
  end

  # A container from before the app changed form runs old code. One without the label was
  # started by something else, such as Compose, and says nothing about it.
  def current?(container) = container.revision.blank? || container.revision == @app.infra_revision.to_s

  # An app that moved to another server, or that Kamal no longer deploys, may have left a
  # container here. So every app of the organization counts, by any label it can have had.
  def also_claimed_by(service)
    App.where(server_id: @app.server_id).or(App.where(organization_id: @app.organization_id)).where.not(id: @app.id)
       .find { |app| self.class.claimed_names(app).include?(service) }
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
    nothing = { container: container.id }
    answer = { **nothing, **(started.present? ? output(encoded) : { truncated: true }) }

    if reply[:timed_out] then outcome(:timed_out, **answer)
    elsif reply[:error].to_s.start_with?(NO_SESSION) then outcome(:not_started, error: reply[:error], **nothing)
    elsif reply[:error].present? || reply[:exit_code].nil? then outcome(:unknown, error: reply[:error], **answer)
    elsif started.empty?
      # Only the server's own refusal proves that nothing ran. Otherwise the marker may
      # have been lost on the way, and the program's output with it.
      _, refused, why = before.partition(REFUSED)
      refused.present? ? outcome(:not_started, error: why.strip, **nothing) : outcome(:unknown, error: reply[:stderr].presence, cut: true, **answer)
    else outcome(reply[:exit_code].zero? ? :succeeded : :failed, exit_code: reply[:exit_code], **answer)
    end
  end

  # The cut first, then the hiding, which is told about the cut: a secret across it is
  # hidden as far as it can be seen. Output that stopped arriving is cut somewhere too.
  # The marker starts with a sign that base64 lacks; its letters would be read as output.
  def output(reply)
    bytes = reply[/\A[^_]*/].unpack1("m")
    truncated = reply.exclude?(ENDED) || bytes.bytesize > MAX_OUTPUT
    { output: @mask.mask(bytes.byteslice(0, MAX_OUTPUT), cut: truncated), truncated: truncated }
  end

  # `cut:` says that the error may not have arrived whole.
  def outcome(status, output: "", truncated: false, error: nil, cut: false, **rest)
    Result.new(status: status, output: output, truncated: truncated, error: error && @mask.mask(error, cut: cut), **rest)
  end
end
