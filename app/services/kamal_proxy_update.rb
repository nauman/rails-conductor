require "securerandom"
require "shellwords"

# Replace a server's kamal-proxy with a named image version, as a HOST-SIDE
# TRANSACTION (ADR 0005, class 3: it stops X to start X').
#
# Why on the host. kamal-proxy fronts every public app on its box, Conductor
# included when Conductor lives there. The moment the old proxy stops, the
# caller's HTTP connection to Conductor goes with it, and a Solid Queue worker
# can be restarted mid-update. So nothing here may depend on Conductor staying
# reachable: the whole update, including going back to the old image, is one
# /bin/sh script that runs detached on the host (setsid + nohup, as the deploy
# user — no root is needed to drive Docker). Conductor uploads it, starts it,
# and returns; the caller reads the outcome later from the status file the
# script keeps, which is the record of truth.
#
# What the script guarantees, in order:
#   1. A host lock: a second update cannot land on a half-finished first.
#   2. Nothing is stopped until the new image is pulled AND accepts the current
#      run command (`<cmd> --help` parses the same flags).
#   3. The old container is renamed, not removed, so going back is a
#      `docker start` of the exact container that was running.
#   4. Verified completion: every route the proxy held is listed again, and
#      every host that answered before answers again (any status but a
#      connection failure or a 5xx). Otherwise it goes back by itself.
#   5. A distinct, loud result when going back also fails.
class KamalProxyUpdate
  VERSION_FORMAT = /\Av\d{1,3}\.\d{1,3}\.\d{1,3}\z/
  RUN_ID_FORMAT = /\A\d{14}-[0-9a-f]{6}\z/
  WORK_DIR = ".conductor/kamal-proxy".freeze # under the SSH user's home

  # Seconds the script waits before touching anything, so the caller's response
  # leaves through the proxy before the proxy stops.
  START_DELAY = 5
  # How long the new proxy has to bring every route and host back.
  VERIFY_SECONDS = 60
  # How long the old proxy has to come back on the way back.
  ROLLBACK_SECONDS = 60
  # docker stop grace: kamal-proxy drains in-flight requests on SIGTERM.
  STOP_GRACE = 10
  # Seconds. The upper end covers Cloudflare's 900 s reuse of idle origin
  # connections with room to spare; below 30 s keep-alive stops being useful.
  IDLE_TIMEOUT_RANGE = (30..3600).freeze
  # What Kamal 2.10.1 substitutes unquoted from ~/.kamal/proxy/run_command.
  KAMAL_SAFE_ARG = %r{\A[A-Za-z0-9._:=/,@+-]+\z}

  RESULTS = {
    "succeeded"          => "The new proxy is running and every route and host came back.",
    "refused"            => "Nothing was changed.",
    "failed_before_stop" => "Nothing was stopped: the old proxy kept serving throughout.",
    "rolled_back"        => "The new proxy did not bring every host back, so the old one was started again and verified.",
    "rollback_failed"    => "URGENT: the new proxy failed AND the old one could not be verified. Public hosts on this server may be down."
  }.freeze

  Plan = Struct.new(:run_id, :target, :script, :checks, keyword_init: true)

  def self.new_run_id = "#{Time.now.utc.strftime('%Y%m%d%H%M%S')}-#{SecureRandom.hex(3)}"

  # timings: tests shorten the waits; production uses the constants.
  # idle_timeout: whole seconds for the NEW container's --idle-timeout, or nil
  # to keep the run command exactly as it is.
  def initialize(server, inspection, ssh: nil, timings: {}, idle_timeout: nil)
    @server = server
    @idle_timeout = idle_timeout
    @inspection = inspection
    @spec = inspection.spec
    @ssh = ssh || SshConnection.new(server)
    @start_delay = timings.fetch(:start_delay, START_DELAY)
    @verify_seconds = timings.fetch(:verify_seconds, VERIFY_SECONDS)
    @rollback_seconds = timings.fetch(:rollback_seconds, ROLLBACK_SECONDS)
    @settle = timings.fetch(:settle, 3)
  end

  # Reasons the update must not start, from the inspection alone.
  def refusals(version)
    reasons = []
    reasons << "version must look like v0.10.5" unless version.to_s.match?(VERSION_FORMAT)
    unless @idle_timeout.nil? || (@idle_timeout.is_a?(Integer) && IDLE_TIMEOUT_RANGE.cover?(@idle_timeout))
      reasons << "idle_timeout must be a whole number of seconds from #{IDLE_TIMEOUT_RANGE.min} to #{IDLE_TIMEOUT_RANGE.max}"
      return reasons
    end
    reasons << "kamal-proxy is already running #{version} with this run command" if @spec.tag == version && new_cmd == @spec.cmd
    reasons.concat(@spec.unsupported.map { |u| "cannot reproduce the container: #{u}" })
    reasons << "the proxy's routes could not be read, so the update could not verify them afterwards" unless @inspection.state_readable
    reasons << "port 80 is not published on IPv4, so hosts cannot be checked" unless @spec.host_address_for(80)
    reasons
  end

  def target_image(version) = "#{@spec.repository}:#{version}"

  # The new container's run command. The old container keeps its own, so the
  # way back never depends on the old image knowing a new flag.
  def new_cmd = @idle_timeout ? @spec.cmd_with_idle_timeout(@idle_timeout) : @spec.cmd

  # What `kamal proxy reboot` should recreate, or nil when nothing is written:
  # no idle timeout asked for, or an argument Kamal's unquoted file cannot carry.
  def kamal_run_command
    return nil unless @idle_timeout
    return nil unless new_cmd.all? { |a| a.match?(KAMAL_SAFE_ARG) }

    new_cmd.join(" ")
  end

  def plan(version, run_id: self.class.new_run_id)
    Plan.new(run_id: run_id, target: target_image(version), script: script(version, run_id), checks: checks)
  end

  # One line per check the script makes before and after: "host scheme".
  def checks
    @inspection.routes.flat_map do |r|
      r.hosts.reject { |h| h.include?("*") }.flat_map do |h|
        r.tls && @spec.host_address_for(443) ? [ [ h, "http" ], [ h, "https" ] ] : [ [ h, "http" ] ]
      end
    end.uniq
  end

  # Upload and start the script. Returns [state, detail]:
  #   :started      the script is running and has reported its pid;
  #   :not_started  it was never launched, so nothing changed;
  #   :uncertain    a launch was sent and not confirmed — it may be running.
  def start!(plan)
    dir = WORK_DIR
    prep = @ssh.execute_with_status(self.class.prepare_command)
    unless prep[:success]
      return [ :not_started, prep[:stderr].to_s.strip.presence || @ssh.error.presence || "could not prepare the host (exit #{prep[:exit_code]})" ]
    end

    return [ :not_started, "upload failed: #{@ssh.error}" ] unless @ssh.upload_content(plan.script, "#{dir}/#{plan.run_id}.sh", mode: 0o700)

    res = @ssh.execute_with_status(self.class.launch_command(plan.run_id))
    return [ :started, "started" ] if res[:success] && res[:stdout].to_s.include?("started")
    # The launcher's own refusal: that run id already exists, so nothing was launched.
    return [ :not_started, res[:stderr].to_s.strip ] if res[:exit_code] == 3

    [ :uncertain, res[:stderr].to_s.strip.presence || @ssh.error.presence || "exit #{res[:exit_code]}" ]
  end

  # Refuses on a host where the script could not outlive the SSH session that
  # starts it: logind configured to kill a user's processes at logout would end
  # it mid-swap. Also refuses with too little disk to keep the status file.
  def self.prepare_command
    <<~SH
      for t in setsid nohup timeout flock curl docker df; do
        command -v "$t" >/dev/null 2>&1 || { echo "$t is not installed on this host" >&2; exit 1; }
      done
      if command -v busctl >/dev/null 2>&1; then
        k=$(busctl get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager KillUserProcesses 2>/dev/null)
        [ "$k" = "b true" ] && { echo "logind kills user processes at logout (KillUserProcesses=yes), so the update could die with the SSH session; refusing" >&2; exit 1; }
      fi
      mkdir -p "$HOME/#{WORK_DIR}" && chmod 700 "$HOME/#{WORK_DIR}" || exit 1
      free=$(df -Pk "$HOME/#{WORK_DIR}" | awk 'NR==2 {print $4}')
      [ "${free:-0}" -ge 10240 ] || { echo "less than 10 MB free for the status file; refusing" >&2; exit 1; }
    SH
  end

  def self.launch_command(run)
    raise ArgumentError, "bad run id" unless run.match?(RUN_ID_FORMAT)

    <<~SH
      cd "$HOME/#{WORK_DIR}" || exit 1
      [ -e #{run}.status ] && { echo "run #{run} already exists; refusing to start it twice" >&2; exit 3; }
      printf 'phase=queued\\n' > #{run}.status || exit 1
      setsid nohup /bin/sh ./#{run}.sh </dev/null >./#{run}.log 2>&1 &
      i=0
      while [ $i -lt 30 ]; do
        grep -q '^pid=' #{run}.status 2>/dev/null && { echo started; exit 0; }
        sleep 0.1 2>/dev/null || sleep 1
        i=$((i+1))
      done
      echo "the script did not report in within 3s" >&2
      tail -n 5 #{run}.log >&2 2>/dev/null
      exit 1
    SH
  end

  # The latest run that was not refused: a refusal (another run held the lock)
  # changed nothing and must not hide the run that did.
  LATEST_RUN = "$(for f in $(ls -t *.status 2>/dev/null); do " \
               'grep -q "^result=refused$" "$f" || { echo "${f%.status}"; break; }; done)'.freeze

  # Read a run's status file and the tail of its log. run_id nil = the latest
  # run that was not refused.
  def self.status(server, run_id: nil, ssh: nil)
    ssh ||= SshConnection.new(server)
    pick = run_id ? Shellwords.escape(run_id) : LATEST_RUN
    res = ssh.execute_with_status(<<~SH)
      cd "$HOME/#{WORK_DIR}" 2>/dev/null || { echo "no proxy update has run on this host" >&2; exit 2; }
      r=#{pick}
      [ -n "$r" ] && [ -f "$r.status" ] || { echo "no such proxy update run" >&2; exit 2; }
      echo "run_id=$r"
      cat "$r.status"
      pid=$(sed -n 's/^pid=//p' "$r.status" | tail -1)
      if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then echo "alive=yes"; else echo "alive=no"; fi
      echo "now=$(date +%s)"
      echo __LOG__
      tail -n 40 "$r.log" 2>/dev/null || true
    SH
    return { ok: false, error: res[:stderr].to_s.strip.presence || ssh.error || "exit #{res[:exit_code]}" } unless res[:success]

    parse_status(res[:stdout].to_s)
  end

  # Phases in which the proxy is, or may be, not serving.
  DISRUPTIVE = %w[stopping starting verifying rolling_back].freeze
  # Every docker call in those phases has a deadline; together they cannot run
  # this long, so a disruptive phase older than this is a hang, not slowness.
  HUNG_AFTER = 600

  def self.parse_status(out)
    head, log = out.split("__LOG__\n", 2)
    fields = {}
    head.to_s.each_line do |line|
      key, value = line.chomp.split("=", 2)
      fields[key] = value if key.present? && value
    end
    result = fields["result"]
    phase = fields["phase"]
    alive = fields["alive"] == "yes"
    age = fields["now"].to_i - fields["phase_at"].to_i if fields["now"] && fields["phase_at"]
    # Only a run still at "queued" never started: any later phase means it ran,
    # whatever else failed to be written.
    never_started = result.nil? && !alive && phase == "queued"
    gone = result.nil? && !alive && !never_started
    hung = result.nil? && alive && DISRUPTIVE.include?(phase) && age && age > HUNG_AFTER
    # A result this reader does not know (a truncated write, say) proves nothing.
    unknown = result.present? && !RESULTS.key?(result)
    urgent = result == "rollback_failed" || unknown || ((gone || hung) && DISRUPTIVE.include?(phase))

    meaning =
      if unknown then "URGENT: the status ends in an unrecognised result (#{result}); it may have been cut short. Check the host."
      elsif result then RESULTS[result]
      elsif never_started then "The script never started; nothing was changed."
      elsif gone then stuck_meaning(phase, urgent)
      elsif hung then "URGENT: phase #{phase} has run #{age}s, longer than any of its steps may. Check the host."
      else "still running (phase #{phase})"
      end

    {
      ok: true,
      run_id: fields["run_id"],
      phase: phase,
      result: result,
      finished: result.present? && !unknown,
      meaning: meaning,
      detail: fields["detail"],
      from_image: fields["from_image"],
      to_image: fields["to_image"],
      outage_ms: fields["outage_ms"]&.to_i,
      started_at: fields["started_at"],
      finished_at: fields["finished_at"],
      urgent: urgent,
      log: log.to_s.lines.last(40).join
    }
  end

  def self.stuck_meaning(phase, urgent)
    return "The update process is gone without a result, in phase #{phase}, before anything was stopped." unless urgent

    "URGENT: the update process is gone without a result, last seen in phase #{phase}. " \
      "Check `docker ps -a --filter name=kamal-proxy` on the host before anything else."
  end

  private

  def q(str) = Shellwords.escape(str.to_s)

  def script(version, run_id)
    raise ArgumentError, "bad run id" unless run_id.match?(RUN_ID_FORMAT)
    raise ArgumentError, "bad version" unless version.to_s.match?(VERSION_FORMAT)

    http_ip, http_port = @spec.host_address_for(80)
    https_ip, https_port = @spec.host_address_for(443) || [ "", "" ]
    new_image = target_image(version)
    check_lines = checks.map { |h, s| "#{h} #{s}" }.join("\n")
    services = @inspection.routes.map(&:service).join("\n")
    help_cmd = Shellwords.join([ "docker", "run", "--rm", new_image ] + new_cmd + [ "--help" ])
    connects = @spec.connect_commands(target: "$NEW_CID").map { |c| "timeout 30 #{c} >/dev/null || return 1" }.join("\n  ")
    connects = ":" if connects.empty?

    <<~SH
      #!/bin/sh
      # Conductor kamal-proxy update #{run_id}: #{@spec.tag} -> #{version}. Generated; do not edit.
      set -u
      RUN=#{q(run_id)}
      C=#{q(@spec.name)}
      PREV="$C-conductor-prev-$RUN"
      DIR="$HOME/#{WORK_DIR}"
      ST="$DIR/$RUN.status"
      OLD_CID=#{q(@spec.container_id)}
      OLD_ID=#{q(@spec.image_id)}
      OLD_IMAGE=#{q(@spec.summary[:image])}
      NEW_IMAGE=#{q(new_image)}
      NEW_TAG=#{q(version)}
      HTTP_ADDR=#{q("#{http_ip}:#{http_port}")}
      HTTPS_IP=#{q(https_ip)}
      HTTPS_PORT=#{q(https_port)}
      KAMAL_DIR="$HOME/.kamal/proxy"
      KAMAL_VERSION_FILE="$KAMAL_DIR/image_version"
      KAMAL_RUN_FILE="$KAMAL_DIR/run_command"
      # Non-empty only when the new run command must outlive a `kamal proxy reboot`.
      PERSIST_RUN=#{q(kamal_run_command)}
      NEW_CMD_TEXT=#{q(new_cmd.join(' '))}
      CHECKS=#{q(check_lines)}
      SERVICES=#{q(services)}
      ESC=$(printf '\\033')

      now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
      ms() { t=$(date +%s%3N 2>/dev/null); case "$t" in *N*|'') echo "$(date +%s)000";; *) echo "$t";; esac; }
      # A status line that cannot be written still reaches the log.
      put() { printf '%s\\n' "$1" >> "$ST" && return 0; echo "STATUS WRITE FAILED: $1"; return 1; }
      say() { echo "[$(now)] $*"; }
      # Returns non-zero when the phase could not be recorded: a disruptive
      # step must not start unless the status says it has.
      phase() { say "phase: $1${2:+ - $2}"; put "phase=$1" && printf 'phase_at=%s\\n' "$(date +%s)" >> "$ST"; }
      finish() {
        put "result=$1"; put "detail=$2"; put "finished_at=$(now)"
        say "result: $1 - $2"
        exit "$3"
      }

      put "pid=$$"
      put "started_at=$(now)"
      put "from_image=$OLD_IMAGE"
      put "to_image=$NEW_IMAGE"

      exec 9>"$DIR/update.lock"
      command -v flock >/dev/null 2>&1 || finish refused "flock is not installed" 3
      flock -n 9 || finish refused "another proxy update holds the lock on this host" 3
      for t in docker curl date sleep grep sed awk timeout; do
        command -v "$t" >/dev/null 2>&1 || finish refused "$t is not installed" 3
      done

      # The plan was made from one look at the host: this container, this image.
      # Checked now and again right before the stop, by CONTAINER id, so a proxy
      # recreated meanwhile (even from the same image) is never stopped and
      # rebuilt from a stale description.
      same_container() {
        [ "$(timeout 15 docker inspect -f '{{.Id}} {{.Image}} {{.State.Running}}' "$C" 2>/dev/null)" = "$OLD_CID $OLD_ID true" ]
      }
      same_container || finish refused "$C is not the container the plan was made from" 3
      if timeout 15 docker inspect "$PREV" >/dev/null 2>&1; then finish refused "$PREV already exists" 3; fi

      say "starting in #{@start_delay}s, so the caller's response can leave first"
      sleep #{@start_delay}

      # host scheme -> status code; 000 unless the whole response arrived (a
      # proxy that sends headers and then stalls must not count as answering).
      probe() {
        if [ "$2" = https ]; then
          code=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' -m 3 --resolve "$1:$HTTPS_PORT:$HTTPS_IP" "https://$1:$HTTPS_PORT/" 2>/dev/null) || code=000
        else
          code=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' -m 3 -H "Host: $1" "http://$HTTP_ADDR/" 2>/dev/null) || code=000
        fi
        echo "${code:-000}"
      }
      # Answered at all: not a connection failure and not a 5xx.
      answers() { case "$1" in ''|000|5??) return 1;; *) return 0;; esac; }

      # Which hosts answer now, and how. Only those must answer afterwards — a
      # stopped app fails before and after, and is not the proxy's doing — and a
      # host that did not 404 before must not 404 after: that is how kamal-proxy
      # answers a host it holds no route for.
      phase probing
      : > "$DIR/$RUN.must" || finish refused "cannot write $DIR" 3
      printf '%s\\n' "$CHECKS" | while read -r h s; do
        [ -n "$h" ] || continue
        code=$(probe "$h" "$s")
        put "before=$h $s $code"
        if answers "$code"; then echo "$h $s $code" >> "$DIR/$RUN.must" || exit 1; fi
      done || finish refused "could not record which hosts answer" 3
      # Held in memory from here on: verification must not depend on a file
      # that could vanish or be truncated mid-update and leave nothing to check.
      MUST=$(cat "$DIR/$RUN.must" 2>/dev/null)
      # With nothing that answers, "afterwards" could not be checked at all.
      [ -n "$MUST" ] || finish refused "no host answered through the proxy before the update, so it could not be verified afterwards" 3

      listed_services() { # container id
        timeout 10 docker exec "$1" kamal-proxy list 2>/dev/null | sed "s/$ESC\\[[0-9;]*m//g" | awk 'NR > 1 && NF { print $1 }'
      }

      # Verified: running, every service listed by exact name, every must-host
      # answering as it did. The deadline is checked between probes too, so one
      # slow pass cannot hold an outage past it.
      verify() { # seconds, container id
        end=$(( $(date +%s) + $1 ))
        while [ "$(date +%s)" -lt "$end" ]; do
          # Running AND still named $C: kamal and the world reach it by name.
          if [ "$(timeout 10 docker inspect -f '{{.State.Running}} {{.Name}}' "$2" 2>/dev/null)" = "true /$C" ]; then
            listed=$(listed_services "$2")
            ok=yes
            printf '%s\\n' "$SERVICES" | while read -r s; do
              [ -z "$s" ] || printf '%s\\n' "$listed" | grep -qxF -- "$s" || exit 1
            done || ok=no
            if [ $ok = yes ]; then
              printf '%s\\n' "$MUST" | while read -r h s was; do
                [ -n "$h" ] || continue
                [ "$(date +%s)" -lt "$end" ] || exit 1
                code=$(probe "$h" "$s")
                answers "$code" || exit 1
                if [ "$code" = 404 ] && [ "$was" != 404 ]; then exit 1; fi
              done || ok=no
            fi
            [ $ok = yes ] && return 0
          fi
          sleep 0.2 2>/dev/null || sleep 1
        done
        return 1
      }

      phase pulling "$NEW_IMAGE"
      timeout 600 docker pull -q "$NEW_IMAGE" >/dev/null || finish failed_before_stop "could not pull $NEW_IMAGE" 4
      put "new_image_id=$(timeout 15 docker image inspect -f '{{.Id}}' "$NEW_IMAGE" 2>/dev/null)"
      phase preflight "the new image must accept the run command: $NEW_CMD_TEXT"
      timeout 60 #{help_cmd} >/dev/null 2>&1 || finish failed_before_stop "$NEW_IMAGE rejects the run command $NEW_CMD_TEXT" 4

      # Kamal's boot files as they were, so the way back puts them back exactly.
      had_kamal_file=no
      if [ -f "$KAMAL_VERSION_FILE" ]; then had_kamal_file=yes; cp "$KAMAL_VERSION_FILE" "$DIR/$RUN.image_version" || finish refused "could not save Kamal's image_version file" 3; fi
      had_run_file=no
      if [ -f "$KAMAL_RUN_FILE" ]; then had_run_file=yes; cp "$KAMAL_RUN_FILE" "$DIR/$RUN.run_command" || finish refused "could not save Kamal's run_command file" 3; fi
      wrote_kamal=no

      # run_command first: for a moment the old version with no new flag is
      # safe to reboot into; the new flag with the old version is not.
      restore_kamal_files() {
        ok=yes
        if [ $had_run_file = yes ]; then cp "$DIR/$RUN.run_command" "$KAMAL_RUN_FILE" || ok=no
        elif [ $wrote_kamal = yes ]; then rm -f "$KAMAL_RUN_FILE" || ok=no; fi
        if [ $had_kamal_file = yes ]; then cp "$DIR/$RUN.image_version" "$KAMAL_VERSION_FILE" || ok=no
        elif [ $wrote_kamal = yes ]; then rm -f "$KAMAL_VERSION_FILE" || ok=no; fi
        [ $ok = yes ] || { put "kamal_files=restore_failed"; say "could not put Kamal's boot files back; check $KAMAL_DIR before any kamal proxy reboot"; }
      }

      NEW_CID=""

      # Bring the OLD container back as $C and prove it serves. Every docker
      # call names a container by the id this script captured, never by a name
      # that may now belong to something else, and nothing is removed unless it
      # is positively the container this script created.
      restore_old() {
        if [ -n "$NEW_CID" ]; then
          timeout 60 docker rm -f "$NEW_CID" >/dev/null 2>&1
        elif mine=$(timeout 15 docker inspect -f '{{.Id}} {{index .Config.Labels "#{KamalProxyRunSpec::RUN_LABEL}"}}' "$C" 2>/dev/null) &&
             [ "${mine#* }" = "$RUN" ]; then
          # Made by this run (its label says so) but its id was never captured:
          # removed by the id read in the same look, never by the name.
          timeout 60 docker rm -f "${mine%% *}" >/dev/null 2>&1
        fi
        if [ "$(timeout 15 docker inspect -f '{{.Name}}' "$OLD_CID" 2>/dev/null)" != "/$C" ]; then
          timeout 30 docker rename "$OLD_CID" "$C" || return 1
        fi
        timeout 60 docker start "$OLD_CID" >/dev/null || return 1
        restore_kamal_files
        verify #{@rollback_seconds} "$OLD_CID"
      }

      go_back() { # reason
        phase rolling_back "$1"
        if restore_old; then
          put "outage_ms=$(( $(ms) - stopped_at ))"
          finish rolled_back "$1; the old proxy is back and verified" 5
        fi
        finish rollback_failed "$1; the old proxy could not be verified either" 6
      }

      create_new() {
        NEW_CID=$(timeout 60 #{@spec.create_command(new_image, run_label: run_id, cmd: new_cmd)}) || { NEW_CID=""; return 1; }
        #{connects}
        timeout 60 docker start "$NEW_CID" >/dev/null || return 1
      }

      same_container || finish refused "$C changed while the image was pulled; nothing was stopped" 3

      phase stopping || finish refused "could not record the stopping phase, so nothing was stopped" 3
      stopped_at=$(ms)
      # By id: if the proxy was replaced since the check above, the stop fails
      # and the replacement is not touched. A failed stop may still have stopped
      # ours (the daemon acted, the answer was lost), so it is brought back and
      # PROVEN, never assumed.
      timeout 60 docker stop -t #{STOP_GRACE} "$OLD_CID" >/dev/null || go_back "docker stop failed"
      timeout 30 docker rename "$OLD_CID" "$PREV" || go_back "docker rename failed"

      phase starting "$NEW_IMAGE"
      create_new || go_back "the new container did not start"

      phase verifying
      verify #{@verify_seconds} "$NEW_CID" || go_back "not every route and host came back within #{@verify_seconds}s"
      put "outage_ms=$(( $(ms) - stopped_at ))"
      # Once more after a pause, while the old container still exists: a proxy
      # that answers once and then falls over must still be able to go back.
      sleep #{@settle}
      verify 15 "$NEW_CID" || go_back "the new proxy stopped answering a few seconds after it came back"

      if [ -n "$PERSIST_RUN" ]; then
        # The new flag only works with the new image, so a later reboot must
        # get both or neither: with no image_version file Kamal boots v0.9.0.
        if [ -d "$KAMAL_DIR" ]; then
          # Each file is written whole and renamed into place; the version goes
          # first, so an interruption between the two leaves v0.10.5 with no
          # new flag, which reboots fine, never the flag with the old version.
          if printf '%s\\n' "$NEW_TAG" > "$DIR/$RUN.new_image_version" &&
             printf '%s\\n' "$PERSIST_RUN" > "$DIR/$RUN.new_run_command" &&
             wrote_kamal=yes && mv "$DIR/$RUN.new_image_version" "$KAMAL_VERSION_FILE"; then
            if mv "$DIR/$RUN.new_run_command" "$KAMAL_RUN_FILE"; then
              put "kamal_files=updated"
            else
              put "kamal_files=version_only"
              say "Kamal's image_version is $NEW_TAG but run_command could not be written; a later kamal proxy reboot keeps the version, not the idle timeout"
            fi
          else
            put "kamal_files=unchanged"
            say "could not write Kamal's boot files; a later kamal proxy reboot will not keep the idle timeout"
          fi
        else
          put "kamal_files=absent"
          say "$KAMAL_DIR does not exist; a later kamal proxy reboot will not keep the idle timeout"
        fi
      elif [ $had_kamal_file = yes ]; then
        printf '%s\\n' "$NEW_TAG" > "$KAMAL_VERSION_FILE"
      fi
      timeout 60 docker rm "$OLD_CID" >/dev/null 2>&1 || say "could not remove $PREV; remove it by hand"
      [ "$(timeout 10 docker inspect -f '{{.State.Running}}' "$NEW_CID" 2>/dev/null)" = true ] ||
        finish rollback_failed "the new proxy stopped after verification, and the old container is already removed" 6
      finish succeeded "$C runs $NEW_IMAGE; every route and host came back" 0
    SH
  end
end
