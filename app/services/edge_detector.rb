# Detects what fronts a server's web traffic (:80/:443): a host Caddy, a
# kamal-proxy container, some other service, or nothing. Runs over SSH and
# persists the result so the fleet can SHOW the edge (and flag mismatches like a
# kamal-proxy-configured app landing on a Caddy host).
class EdgeDetector
  EDGE_TYPES = %w[caddy kamal_proxy other none unknown].freeze
  # The two that decide how an app is deployed.
  SETTLED = %w[caddy kamal_proxy].freeze

  # Non-privileged probes (deploy user is in the docker group; no sudo needed).
  DETECT_COMMAND = <<~BASH
    echo "KAMAL_PROXY:$(docker ps --filter 'name=^/kamal-proxy$' --format '{{.Image}}' 2>/dev/null | head -1)"
    echo "KAMAL_PROXY_STATE:$(docker inspect kamal-proxy --format '{{.State.Status}}' 2>/dev/null || echo none)"
    echo "CADDY:$(pgrep -x caddy >/dev/null 2>&1 && echo yes || echo no)"
    echo "CADDY_ON_HOST:$(for pid in $(pgrep -x caddy 2>/dev/null); do grep -qE 'docker|containerd|libpod|kubepods|lxc' "/proc/$pid/cgroup" 2>/dev/null; [ $? -eq 1 ] && echo yes; done | head -1)"
    echo "CADDY_LISTENS:$(curl -s --max-time 3 http://localhost:2019/config/apps/http/servers 2>/dev/null | grep -cE '"listen":[[][^{]*"(0[.]0[.]0[.]0|[[]::[]])?:(80|443)"')"
    echo "KAMAL_PROXY_LISTENS:$(docker port kamal-proxy 2>/dev/null | grep '/tcp' | grep -cE '0[.]0[.]0[.]0:(80|443)$')"
    echo "CADDY_ADMIN:$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 http://localhost:2019/config/ 2>/dev/null || echo 000)"
    echo "PORT80:$(ss -tln 2>/dev/null | grep -cE ':80 ')"
    echo "PORT443:$(ss -tln 2>/dev/null | grep -cE ':443 ')"
  BASH

  attr_reader :server, :ssh, :error, :unrecorded

  def initialize(server, ssh: SshConnection.new(server))
    @server = server
    @ssh = ssh
    @error = nil
  end

  def detect
    return failure("SSH not configured") unless server.ssh_configured?

    output = ssh.execute(DETECT_COMMAND)
    return failure(ssh.error) unless ssh.success?

    self.class.classify(output)
  end

  def detect_and_update!
    result = detect
    return false unless result

    previous = server.edge_type
    server.update!(edge_type: result[:edge_type], edge_detail: result[:edge_detail], edge_checked_at: Time.current)
    record_edge_change(previous, result[:edge_type]) if previous.present? && previous != result[:edge_type]
    true
  rescue => e
    failure("Update failed: #{e.message}")
    false
  end

  # What runs unasked, before a Kamal deploy to a server whose web server is not on record.
  # The record decides how every app on the server is deployed, so it writes only what is
  # proven, and only while nothing can run there: apps that run are left as they are, and
  # `unrecorded` says what was seen. A person who asks (detect_and_update!) gets the
  # best guess. True when the record was filled in. `rerun` says that the
  # deploy that asks was started before, so its release may be running.
  def fill_in!(rerun: false)
    return false if SETTLED.include?(server.edge_type)

    result = detect
    return false unless result&.dig(:proven)

    if rerun || anything_deployed?
      @unrecorded = result[:edge_detail]
      return false
    end

    server.update!(edge_type: result[:edge_type], edge_detail: result[:edge_detail], edge_checked_at: Time.current)
    true
  rescue StandardError => e
    server.restore_attributes # the deploy goes on with what is on record
    failure("Update failed: #{e.message}")
    false
  end

  # An edge change is a FORM change for every app on the box (ADR 0004): what the
  # edge targets changes, so what each app left behind on the old edge becomes
  # residue. The edge lives on Server, not App, so it can't go through
  # AppFormChange's attribute path — record a revision per affected app directly,
  # rather than letting a fleet-wide shape change leave no trace at all.
  def record_edge_change(from, to)
    server.apps.find_each do |app|
      next unless app.ever_deployed?

      # Lock the row: a concurrent AppFormChange or a second detection run would
      # otherwise compute the same next revision, and the unique index would
      # roll one of them back — losing that history silently.
      app.with_lock do
        app.reload
        next_revision = app.infra_revision + 1
        app.update_column(:infra_revision, next_revision)
        app.infra_revisions.create!(
          revision: next_revision,
          changes_made: { "server_edge_type" => [ from, to ] },
          reason: "edge on #{server.name} changed #{from} → #{to}"
        )
      end
    end
  rescue StandardError => e
    # Never fail detection because history-writing failed — the detected edge is
    # still the truth and callers depend on it.
    Rails.logger.warn("[edge-detector] could not record edge-change revisions: #{e.message}")
  end

  def success?
    @error.nil?
  end

  # Pure classification from the probe output — the testable core.
  def self.classify(output)
    return { edge_type: "unknown", edge_detail: "No probe output" } if output.to_s.strip.empty?

    v = {}
    output.to_s.lines.each do |line|
      key, sep, val = line.strip.partition(":")
      v[key] = val.strip if sep == ":"
    end

    caddy         = v["CADDY"] == "yes" || v["CADDY_ADMIN"] == "200"
    proxy_present = v["KAMAL_PROXY"].to_s != ""
    proxy_running = v["KAMAL_PROXY_STATE"] == "running"
    port_edge     = v["PORT80"].to_i.positive? || v["PORT443"].to_i.positive?

    if caddy
      detail = "Host Caddy"
      detail += " (Admin API)" if v["CADDY_ADMIN"] == "200"
      # Flag the exact trap seen in production: a kamal-proxy container sitting
      # inert behind a Caddy edge.
      detail += " — note: an inert kamal-proxy container is also present" if proxy_present && !proxy_running
      # An app may run a Caddy of its own, and a Caddy may stand behind another web server.
      proven = v["CADDY_ON_HOST"] == "yes" && v["CADDY_LISTENS"].to_i.positive? && port_edge && !proxy_running
      { edge_type: "caddy", edge_detail: detail, proven: proven }
    elsif proxy_running
      { edge_type: "kamal_proxy", edge_detail: "kamal-proxy (#{v['KAMAL_PROXY']})",
        proven: v["KAMAL_PROXY_LISTENS"].to_i == 2 }
    elsif port_edge
      { edge_type: "other", edge_detail: "Unrecognized service on :80/:443" }
    else
      { edge_type: "none", edge_detail: "No web edge detected" }
    end
  end

  private

  # Also a deploy that failed: its release may have started before a migration stopped it.
  # Until it is marked deploying, a deploy has started nothing, so two first deploys at
  # once don't keep each other from seeing the web server.
  def anything_deployed?
    server.apps.any? { |app| app.ever_deployed? || app.container_running? } ||
      Deployment.where(app: server.apps).or(Deployment.where(server: server))
                .where.not(status: %w[pending blocked building]).exists?
  end

  def failure(message)
    @error = message
    nil
  end
end
