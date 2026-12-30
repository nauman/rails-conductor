require "shellwords"

# Replaces a Kamal release behind host Caddy without a moment in which nothing serves.
#
# Kamal starts the new container, waits until Docker calls it healthy, and then stops the
# old one. Between those two it asks nobody anything, so with host Caddy the old release
# went away while visitors were still sent to it. The generated overlay therefore gives
# the new container its own port and a health check that also wants a file, GATE. While
# Kamal waits for that check, this class warms the new release, moves the visitors to it,
# makes sure they arrive, and writes the file. Kamal then stops a release nobody is on.
#
# If any of that fails, the file is never written: Kamal gives up on the new container
# after DEPLOY_TIMEOUT, and the old one was never touched.
#
# The port that serves is App#port. It changes with every release.
class SideBySideRelease
  class Refused < StandardError; end

  # In the container's own file system: it stays through a restart, and goes with it.
  GATE = "/tmp/conductor-serving".freeze
  # Written before visitors are sent back, so that the watch keeps its hands off.
  LEAVING = "/tmp/conductor-leaving".freeze

  # How long Kamal waits for the new container. Everything below has to fit in it: the last
  # attempt at a move starts at LAST_MOVE, and can take EDGE_WAIT for the app's lock, 60
  # seconds for the server's (CaddyClient) and six questions of ASK_TIMEOUT. That is 360,
  # and the watch looks at Caddy after that, at 420 at the latest.
  DEPLOY_TIMEOUT = 480
  # Until the container answers its health check.
  PATIENCE = 120
  WARM_SECONDS = 45
  # Visitors are not moved later than this: what follows still needs time of Kamal's.
  LAST_MOVE = 180
  EDGE_WAIT = 30
  EDGE_TRIES = 4
  # Visitors on a release that has stopped: worth waiting for longer than anything else.
  RETURN_TRIES = 12
  # Longer than the move and its checks take, and early enough for Kamal to notice.
  WATCH_SECONDS = 240
  SSH_TIMEOUT = 90
  # One question to Caddy or a container, so that a server that hangs cannot stretch a
  # move past the moment at which Kamal gives up.
  ASK_TIMEOUT = 15

  # CaddyClient and EdgeMove set no limit of their own.
  Bounded = Struct.new(:ssh) do
    def execute_with_status(command, input: nil, timeout: ASK_TIMEOUT) = ssh.execute_with_status(command, input:, timeout:)
    def error = ssh.error
  end

  attr_reader :port, :error

  def initialize(app, ssh:, log:, pause: 1, patience: PATIENCE)
    @app = app
    @ssh = ssh
    @log = log
    @pause = pause
    @patience = patience
    @lines = Queue.new
  end

  # Before anything is built: where the app serves now, and a free port for the release.
  def prepare!
    refuse("it is in maintenance mode, and moving its visitors would end that. Take it live first") if app.maintenance_mode?
    refuse("it has no domain") if app.domain.blank?

    @recorded_port = app.published_port
    adopt_live_port
    @old_port = app.published_port
    refuse("its host port is not recorded") if @old_port.blank?

    @port = app.candidate_ports.find { |port| port != @old_port && free?(port) }
    refuse("no port in #{app.candidate_ports.minmax.join('-')} is free on #{app.server.name}") unless @port
    # Two releases still run after a deploy that was cut off. `kamal deploy` begins by
    # stopping all but one of them, and does not ask Caddy which one has the visitors.
    stop_all_but(@old_port) if answers?(@old_port)
    flush
    log.call("Side by side: #{@old_port} serves until the new release answers on #{@port}")
    self
  end

  # Runs the block, which is Kamal, and moves the visitors while it waits. True when the
  # block was successful and they are on the new release.
  def around
    done = false
    worker = Thread.new { Rails.application.executor.wrap { switch } }
    begin
      done = yield
    ensure
      # The worker may be in the middle of a move, and what follows depends on how it ended.
      @stopping = true
      worker.join
      settle unless done && @serving
      flush
    end
    done && @serving ? finish : false
  end

  # The worker's lines, written by the thread that owns the deployment record.
  def flush
    log.call(@lines.pop) until @lines.empty?
  end

  # Real requests, in rounds, until `quick` rounds in a row are fast: a worker that has
  # just started needs several seconds for its first ones. Fails when three rounds in a
  # row have an error. A release that is only slow is let through at the end of the time.
  def self.warm_up(port:, path:, domain:, seconds: WARM_SECONDS, quick: 3)
    base = "http://127.0.0.1:#{Integer(port)}"
    health, home, host = [ "#{base}#{path}", "#{base}/", "Host: #{domain}" ].map { |word| Shellwords.escape(word) }
    <<~SH
      # conductor-warm
      ask() { curl -s -o /dev/null -m 15 -H #{host} -H 'X-Forwarded-Proto: https' -w '%{http_code} %{time_total}' "$1"; }
      end=$(( $(date +%s) + #{Integer(seconds)} )); quick=0; bad=0; last=none
      while :; do
        slow=0; wrong=0
        for url in #{health} #{home} #{home}; do
          answer=$(ask "$url") || answer="000 0"
          code=${answer%% *}; took=${answer##* }
          case "$code" in
            2??|3??) ;;
            4??) [ "$url" = #{health} ] && { wrong=1; last=$code; } ;;
            *) wrong=1; last=$code ;;
          esac
          [ "${took%%[.,]*}" -ge 1 ] 2>/dev/null && slow=1
        done
        if [ $wrong -eq 1 ]; then quick=0; bad=$((bad + 1)); else bad=0; fi
        [ $bad -ge 3 ] && { echo "answers $last"; exit 1; }
        if [ $wrong -eq 0 ] && [ $slow -eq 0 ]; then quick=$((quick + 1)); elif [ $wrong -eq 0 ]; then quick=0; fi
        [ $quick -ge #{Integer(quick)} ] && { echo "answers quickly"; exit 0; }
        if [ "$(date +%s)" -ge "$end" ]; then
          [ $wrong -eq 1 ] && { echo "answers $last"; exit 1; }
          echo "still slow after #{Integer(seconds)} seconds"; exit 0
        fi
        [ $wrong -eq 1 ] && sleep 1
      done
    SH
  end

  # Runs on the server, for the case that Conductor dies after it moved the visitors and
  # before it wrote the file: Kamal would then stop the release they are on. Caddy is asked,
  # so it does nothing when they were never moved, or were moved back.
  def self.watch(container:, port:, admin_port:, seconds: WATCH_SECONDS)
    script = <<~SH
      sleep #{Integer(seconds)}
      curl -s -m 10 http://127.0.0.1:#{Integer(admin_port)}/config/ | grep -q '"127\.0\.0\.1:#{Integer(port)}"' || exit 0
      docker exec #{Shellwords.escape(container)} sh -c 'test -f #{LEAVING} || touch #{GATE}'
    SH
    "setsid nohup sh -c #{Shellwords.escape(script)} conductor-watch </dev/null >/dev/null 2>&1 &"
  end

  private

  attr_reader :app, :ssh, :log

  def refuse(why) = raise(Refused, "#{app.name} cannot be deployed side by side: #{why}")

  # Caddy knows better than the record: a deploy that was cut off can have moved the
  # visitors without writing it down.
  def adopt_live_port
    dials = caddy.addresses_for(app.domain)
    return if dials.empty? || dials == [ app.home_upstream ]
    refuse("#{app.domain} goes to #{dials.join(' and ')}, which is not an address of its own") unless dials.one? && app.loopback_upstreams.include?(dials.first)

    live = Integer(dials.first[/\d+\z/])
    log.call("#{app.domain} is served from port #{live}, and #{app.published_port} was recorded; using #{live}")
    record(live)
  rescue CaddyClient::Error => e
    refuse("Caddy could not be asked where its visitors go (#{e.message})")
  end

  # Not through a save: where the visitors are must be recorded even for an app whose
  # other settings no longer validate.
  def record(port) = app.update_columns(port: port, updated_at: Time.current)

  def free?(port)
    result = ssh.execute_with_status("ss -ltnH 'sport = :#{Integer(port)}'")
    result[:success] && result[:output].to_s.strip.empty?
  end

  # --- while Kamal waits -------------------------------------------------------------

  def switch
    container = wait_for_container or return
    # Asked before anybody is moved: a release that cannot be told to go on would be
    # stopped by Kamal with the visitors on it.
    return give_up("no command can be run in the new container") unless in_container(container, "test -d /tmp && test -w /tmp")
    return unless warm

    reachable_before = through_caddy?
    watch = self.class.watch(container:, port: @port, admin_port: app.server.caddy_admin_port)
    return give_up("the server could not watch over the move") unless remote(watch, timeout: ASK_TIMEOUT)[:success]
    return if stopping?
    return give_up("it took too long to get ready") if now - @seen_at > LAST_MOVE

    move_to(@port)
    arrived = eventually(EDGE_TRIES) { through_caddy? }
    # When the old release could not be reached like this either, the answer says nothing
    # about the new one, and there is nothing better to go back to.
    say("WARNING: #{app.domain} does not answer through Caddy, and did not before this release") unless arrived || reachable_before
    return turn_back(container, "visitors did not reach it through Caddy") if reachable_before && !arrived
    return turn_back(container, "Kamal could not be told that it serves") unless eventually(EDGE_TRIES) { in_container(container, "touch #{GATE}") }

    serving
  rescue StandardError => e
    give_up(e.message)
  end

  def serving
    @serving = true
    say("Visitors are on the new release; Kamal may stop the old one")
  end

  # Unless the watch was first: Kamal is stopping the old release then, and there is no
  # way back.
  def turn_back(container, why)
    in_container(container, "touch #{LEAVING}")
    return serving if in_container(container, "test -f #{GATE}")

    go_back
    give_up(why)
  end

  def wait_for_container
    deadline = now + LAST_MOVE + DEPLOY_TIMEOUT
    until stopping?
      container = mine.find { |entry| entry[:ports].include?(@port) }
      @seen_at ||= now if container
      @container = container[:id] if container
      return @container if container && answers?(@port)
      return give_up("it did not answer #{health_path} within #{@patience} seconds") if @seen_at && now - @seen_at > @patience
      return give_up("Kamal did not start it") if now > deadline

      sleep @pause
    end
  end

  def warm
    result = remote(self.class.warm_up(port: @port, path: health_path, domain: app.domain))
    say("The new release #{result[:output].to_s.strip.presence || 'did not finish its warm-up'}")
    return true if result[:success]

    give_up("it did not answer real requests")
  end

  # The time runs out before Kamal's does, so an unclear answer is asked about again
  # instead of being left for Kamal to stop one of the two.
  def move_to(port)
    tries ||= 0
    EdgeLock.hold(app, wait: EDGE_WAIT) do
      moved = EdgeMove.new(App.find(app.id), ssh: Bounded.new(ssh), edge: edge).to("127.0.0.1:#{port}")
      @on = port
      say("Moved #{moved.join(', ')} to port #{port}")
    end
  rescue EdgeMove::Unclear
    # Taken as moved until Caddy says otherwise: it decides whether there is a way back.
    @on = :unclear
    raise if (tries += 1) >= EDGE_TRIES || (port == @port && now - @seen_at > LAST_MOVE)

    sleep @pause
    retry
  end

  def go_back
    move_to(@old_port)
  rescue StandardError => e
    say("Could not move the visitors back to port #{@old_port}: #{e.message}")
  end

  # --- when Kamal has ended ----------------------------------------------------------

  def finish
    record(@port)
    stop_all_but(@port)
    flush
    true
  end

  # Kamal failed, or never got its answer. It has stopped the new container, unless it was
  # cut off, and the old one, if it had come that far. So: whichever still answers.
  def settle
    if eventually(3) { answers?(@old_port) }
      return stop_all_but(@old_port, only: [ @port ]) if on_the_old? || eventually(RETURN_TRIES) { go_back; on_the_old? }

      stay_reachable
    elsif answers?(@port)
      move_to(@port) unless @on == @port
      record(@port)
      say("The old release has stopped, so visitors stay on the new one (port #{@port})")
    else
      say("ERROR: neither release of #{app.name} answers. Caddy was left as it is")
    end
  rescue StandardError => e
    say("ERROR: could not tidy up after the failed release: #{e.message}. Look at the routes on #{app.server.name}")
  end

  def on_the_old? = @on.nil? || @on == @old_port

  # Caddy will not send the visitors back, and Kamal has stopped the release they are sent
  # to. That one runs again, next to the old one, until somebody has looked at Caddy.
  def stay_reachable
    started = @container && remote("docker start #{Shellwords.escape(@container)}")[:success]
    say("ERROR: the visitors of #{app.name} could not be moved back to port #{@old_port}. " \
        "#{started ? "The new release was started again for them" : "The new release could not be started again either"}, " \
        "and the old one still runs. Look at the routes on #{app.server.name}, then deploy again")
  end

  # What Kamal does not know about: a container that somebody started by hand, or one
  # that an earlier deploy left when it was cut off. Never one on a port of another app.
  def stop_all_but(keep, only: [ @recorded_port, @old_port, *app.candidate_ports ])
    mine.each do |entry|
      next if entry[:ports].include?(keep) || (entry[:ports] & only).empty?

      say("Stopping #{entry[:name]} (port #{entry[:ports].join(', ')})")
      remote("docker stop -t 30 #{Shellwords.escape(entry[:id])}")
    end
  end

  def caddy = @caddy ||= CaddyClient.new(app.server, ssh_connection: Bounded.new(ssh))
  def edge = Edge::CaddyAdapter.new(app.server, client: caddy)

  # --- the server --------------------------------------------------------------------

  def mine
    listing = remote(%(docker ps --format '{{.ID}}|{{.Names}}|{{.Label "service"}}|{{.Ports}}'))
    return [] unless listing[:success]

    listing[:output].to_s.lines.map(&:strip).filter_map do |line|
      id, name, service, ports = line.split("|", 4)
      { id:, name:, ports: ports.to_s.scan(/:(\d+)->/).flatten.map(&:to_i).uniq } if mine?(name, service)
    end
  end

  # Exact names only, because these are stopped: App#kamal_service_candidates also gives
  # the name without its hyphens, and foobar is not foo-bar. A container without a label
  # was started by hand, and is known by the name Kamal would have used.
  def mine?(name, service)
    names = [ app.resource_key, app.slug, app.kamal_service ].uniq
    service.present? ? names.include?(service) : names.any? { |own| name == "#{own}-web" || name.start_with?("#{own}-web-") }
  end

  def answers?(port)
    remote("curl -s -o /dev/null -m 10 -w '%{http_code}' #{Shellwords.escape("http://127.0.0.1:#{port}#{health_path}")}")[:output].to_s.strip == "200"
  end

  # As a visitor comes in, without leaving the server. The certificate is not the question.
  def through_caddy?
    scheme, port = app.ssl_enabled? ? [ "https", 443 ] : [ "http", 80 ]
    result = remote("curl -sk -o /dev/null -m 15 -w '%{http_code}' --resolve #{Shellwords.escape("#{app.domain}:#{port}:127.0.0.1")} " \
                    "#{Shellwords.escape("#{scheme}://#{app.domain}#{health_path}")}", timeout: ASK_TIMEOUT + 5)
    result[:output].to_s.strip == "200"
  end

  def in_container(id, command) = remote("docker exec #{Shellwords.escape(id)} sh -c #{Shellwords.escape(command)}", timeout: ASK_TIMEOUT)[:success]

  def remote(command, timeout: SSH_TIMEOUT) = ssh.execute_with_status(command, timeout:)

  def health_path = app.health_check_path.presence || "/up"

  def eventually(tries)
    tries.times do |i|
      return true if yield
      sleep @pause if i < tries - 1
    end
    false
  end

  def stopping? = @stopping
  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def say(line) = @lines << line

  def give_up(why)
    @error = "The new release gets no visitors: #{why}"
    say(@error)
    nil
  end
end
