# Deploy preflight — the gate that turns the four deploy rituals into checks
# instead of habits. Runs before Conductor dispatches a deploy and reports:
#
#   migrations — is there a post-deploy migrate+abort_if_pending gate for this
#                deploy method? (kamal: yes/fail-loud; docker/native: not yet)
#   seeds      — has a seed run been recorded for this app? (the seed ledger)
#   audit      — the target server's last ServerAudit rollup (block on at_risk)
#   threads    — an explicit deploy_hold an agent sets while a thread is owed
#   published_port — explicit host coordinate for Caddy container apps
#
# A :fail row blocks the deploy (callers pass force: to override); :warn is
# surfaced but does not block. Pure read — no SSH, no side effects.
class DeployPreflight
  # How an operator declares that a readable image is deliberate. Owned by the
  # gate that honours it (ImageVisibilityGate); named here for the row that reports it.
  PUBLIC_ACK = ImageVisibilityGate::PUBLIC_ACK

  Check  = Struct.new(:key, :label, :status, :detail, keyword_init: true)
  Result = Struct.new(:checks, keyword_init: true) do
    def blocked? = checks.any? { |c| c.status == :fail }

    def status
      return :blocked  if blocked?
      return :warnings if checks.any? { |c| c.status == :warn }
      :clear
    end

    def summary = checks.map { |c| "#{c.key}=#{c.status}" }.join(" ")
  end

  # Order fixed for a stable UI table: gates first, informational last.
  def initialize(app)
    @app = app
  end

  def check
    Result.new(checks: [ published_port_check, migrations_check, seeds_check, build_check,
                         contract_check, venue_check, image_visibility_check, audit_check,
                         threads_check, residue_check ])
  end

  private

  # TWO MIGRATIONS ARE OUTSTANDING, and both were deliberately left as per-app
  # decisions rather than a bulk flip — flipping live apps together changes their
  # shape on a deploy nobody is watching. Which means the reminder has to arrive
  # where the decision is made: at this app's deploy. A list somewhere else is a list
  # nobody reads.
  #
  # WARN, never block. These apps deploy correctly today; the point is that each
  # deploy is a moment someone can decide, not that deploys should stop.
  def contract_check
    return skip(:contract, "Kamal contract", "not a kamal app") unless @app.kamal?
    if @app.self_describing?
      return ok(:contract, "Kamal contract", "generates its own deploy config and git-safe secrets")
    end

    warn(:contract, "Kamal contract",
         "predates the contract, so this deploy writes RAW SECRET VALUES into .kamal/secrets " \
         "instead of git-safe pointers. Adopt it on the deploy-config page; the ritual " \
         "migrate-to-self-describing walks one app across, and the first step is comparing this " \
         "app's own secrets file against Conductor's env — a key present there and missing here " \
         "disappears silently.")
  end

  def venue_check
    return skip(:venue, "Build venue", "native app — no image is built") if @app.build_location_summary.nil?
    if @app.docker?
      return ok(:venue, "Build venue", @app.source_image.present? ? "nothing is built: #{@app.source_image} is pulled" : "target (a docker app is built on its own server)")
    end
    unless @app.build_venue_inherited?
      return ok(:venue, "Build venue", "#{@app.build_venue} (chosen)")
    end

    warn(:venue, "Build venue",
         "this app has not chosen where it builds, so the venue is still whatever the SSH key " \
         "configuration happens to select — today that is #{@app.build_location_summary}. " \
         "Choosing `control` builds on Conductor's own box instead of the machine serving this app.")
  end

  # Where the image gets built, BEFORE the click rather than in a log afterwards.
  # Conductor does not decide this: kamal reads `builder.remote` from the app's own
  # repo and the docker path builds over SSH on the target, so a UI user can start a
  # build on a production box without ever choosing to. Warn, never block — it is
  # often deliberate (avoiding arm64 emulation, say), and a gate on someone else's
  # config would be a gate nobody can satisfy from here.
  def build_check
    summary = @app.build_location_summary
    return skip(:build, "Build host", "native app — no image is built") if summary.nil?

    # Where the NEXT build would be placed, beside where the last one ran. The two
    # differ while an app's own repo still pins a builder, and seeing both is how an
    # operator learns that Conductor's choice is not yet the one taking effect.
    if @app.docker?
      return skip(:build, "Build host", "nothing is built: a published image is pulled") if @app.source_image.present?

      return ok(:build, "Build host", "next build: #{@app.server&.name || "the app's own server"} · last build: #{summary}")
    end

    ladder = BuildPlacement.new(@app).ladder
    intended = ladder.find(&:available?) || ladder.last
    if intended.venue != :control
      return ok(:build, "Build host", "next build: #{intended} · #{intended.tradeoff} · last build: #{summary}")
    end
    # Never deployed is not a risk, it is an absence — the row still shows the
    # sentence, but warning on it would make "clear" unreachable for every new app
    # and train people to read past the warnings that mean something.
    return skip(:build, "Build host", summary) if @app.build_host.blank?
    # Falling through to control means every other rung was unavailable. Say WHY
    # each one was passed over: "it builds on a production box" is a complaint,
    # "CI has no workflow and no host is opted in as a builder" is a next step.
    # Say what THIS placement costs, not just that the others were unavailable.
    # "it builds on a production box" plus the trade-off is a decision; the bare
    # fact is trivia the operator has to already understand to act on.
    return warn(:build, "Build host",
                "#{summary} · #{intended.tradeoff} · #{ladder_explanation(ladder)}") if @app.builds_on_a_serving_box?

    ok(:build, "Build host", summary)
  end

  # The rungs that were rejected, with the reason each one could not take the work.
  # Takes the ALREADY-COMPUTED ladder. Rebuilding it here re-ran the GitHub billing
  # probe — doubling the latency, and letting a transient answer contradict the
  # very placement being explained.
  def ladder_explanation(ladder)
    rejected = ladder.reject(&:available?)
    return "no cheaper build venue is available" if rejected.empty?

    "unavailable: " + rejected.map { |c| "#{c.venue} (#{c.reason.to_s.tr('_', ' ')})" }.join(", ")
  end

  def published_port_check
    caddy_container = @app.server&.edge_type == "caddy" && (@app.kamal? || @app.docker?)
    return skip(:published_port, "Host-published port", "not required for this deploy shape") unless caddy_container

    if @app.published_port.present?
      ok(:published_port, "Host-published port", "127.0.0.1:#{@app.published_port} recorded")
    else
      fail_row(:published_port, "Host-published port",
               "host-published port is not recorded — never substitute the container runtime port")
    end
  end

  # Reads the STORED rollup — no SSH, so this is safe on a page render and in a
  # deploy. WARNs rather than fails: residue is usually harmless right until a
  # deploy trips over it, and blocking every deploy on a leftover container
  # would be worse than the problem.
  def residue_check
    # An app that has never deployed cannot have left anything on a box, so
    # "not yet checked" is not worth a warning — it would fire on every new app.
    return ok(:residue, "Form residue", "nothing deployed yet") unless @app.ever_deployed?

    if @app.residue_checked_at.nil?
      return warn(:residue, "Form residue", "never checked — run a residue check to know")
    end

    findings = @app.residue
    # No view helpers in a service object; and a stale result must say so rather
    # than pass as current.
    label = @app.residue_stale? ? " (stale — last checked #{@app.residue_checked_at.to_fs(:short)})" : ""

    return ok(:residue, "Form residue", "no leftovers from a previous shape#{label}") if findings.empty?

    warn(:residue, "Form residue",
         findings.map { |f| "#{f[:kind]}: #{f[:detail]}" }.join(" · ") + label)
  end




  # NOTE: this is a *capability* check, not a live migration probe. It reports
  # whether the deploy method has a post-deploy migrate+abort_if_pending gate — it
  # does NOT inspect pending migrations or drift (the real migrate runs after the
  # release swaps; live pre-deploy drift detection is slot-24 remaining work).
  def migrations_check
    if @app.migrate_command.present?
      if @app.native?
        return warn(:migrations, "Migration gate",
                    "migrate_command `#{@app.migrate_command}` is set, but native apps have no image to run it " \
                    "from — it does not run; apply migrations by hand")
      end
      secrets = @app.migration_env_variables.size
      check = @app.migrates? ? "then db:abort_if_pending_migrations after the swap as the check" : "post-deploy check off (migrates is false)"
      return ok(:migrations, "Migration gate",
                "pre-swap: `#{@app.migrate_command}` runs from the NEW image in a one-off container before traffic " \
                "moves, with #{secrets} migration-only #{'secret'.pluralize(secrets)}; a failure stops the deploy. #{check.capitalize}.")
    end

    unless @app.rails? || @app.migrates?
      return ok(:migrations, "Migration gate", "none: this app does not migrate the Rails way. Set a migrate command if it has migrations of its own.")
    end

    return warn(:migrations, "Migration gate", @app.migration_gate_off_warning) unless @app.migrates? || @app.native?

    if @app.docker?
      ok(:migrations, "Migration gate",
         "pre-swap: bin/rails db:migrate, then db:abort_if_pending_migrations, in a one-off container of the NEW image. " \
         "A failure stops the deploy with the running release untouched. An app without bin/rails needs migrates: false.")
    elsif @app.kamal?
      ok(:migrations, "Migration gate",
         "post-deploy gate present (db:migrate + abort_if_pending, fail-loud). Runs AFTER the release swaps — not a pre-deploy drift check.")
    else
      warn(:migrations, "Migration gate",
           "no post-deploy migration gate for #{@app.deploy_method} — migrations run unguarded; apply/verify by hand")
    end
  end

  # Evaluate the LATEST ledger entry: a recent failed seed run must block (a gate
  # that only looks at successes would wave through an app with a known failure).
  def seeds_check
    last = @app.seed_applications.order(:created_at).last
    # A recorded failure still blocks below; only an EMPTY ledger is answered by
    # the app saying it has nothing to seed.
    if last.nil? && !@app.seeds_needed?
      ok(:seeds, "Seeds", "app declares no deploy seeds")
    elsif last.nil?
      warn(:seeds, "Seeds", "no seed run recorded for this app — run/record seeds if it needs them")
    elsif last.status == "failed" && @app.seed_on_next_deploy? && @app.kamal?
      # A seed retry is explicitly queued for THIS deploy — it will re-run the
      # failed seeds, so the failed record must not block the deploy that repairs
      # it (otherwise the only escape is Force, which bypasses every other gate).
      # Only Kamal actually runs seeds, so the downgrade is Kamal-only.
      warn(:seeds, "Seeds", "the most recent seed run failed — a retry is queued for this deploy")
    elsif last.status == "failed"
      fail_row(:seeds, "Seeds",
               "the most recent seed run failed (#{last.applied_at&.to_date || last.created_at.to_date}) — resolve it, or toggle 'seed on next deploy' to retry")
    elsif last.proven?
      ok(:seeds, "Seeds", "last seed run succeeded #{last.applied_at.to_date}")
    else
      # succeeded-without-evidence, or pending — never a free green.
      warn(:seeds, "Seeds", "latest seed record is unproven (#{last.status}, no applied_at) — re-run to confirm")
    end
  end

  # Only an explicit "secure" (and fresh) grade is OK. Anything unrecognized —
  # nil, a typo, a future status — must NOT fall through to secure (fail-open).
  def audit_check
    server = @app.server
    return skip(:audit, "Server audit", "no server attached") unless server

    # STALENESS DOWNGRADES REASSURANCE, NEVER A WARNING.
    #
    # An old grade is weak evidence, and the correct response depends on which way it
    # points. A stale `secure` or `attention` should stop reassuring — it is a claim
    # about the past. A stale `at_risk` must KEEP BLOCKING: nothing about time passing
    # is evidence that exposure was fixed, and an unreachable host, a stopped
    # scheduler or repeated failed audits would otherwise clear a security gate by
    # doing nothing at all.
    #
    # The first version of this check ran before the whole case and downgraded every
    # stale grade, which turned "a stale at_risk blocks forever" into "a stale at_risk
    # blocks nothing". The original was annoying; that was unsafe. Only a COMPLETED
    # audit may lower an at_risk, and `force: true` remains the operator's escape
    # hatch for when they know better.
    if server.last_audit_status.present? && server.last_audit_status != "at_risk" && !server.audit_fresh?
      return warn(:audit, "Server audit",
                  "#{server.name}'s last audit graded '#{server.last_audit_status}' on " \
                  "#{server.last_audit_at&.to_date || 'an unknown date'} and is stale — that is evidence " \
                  "about the past, not today. Re-run the audit to get a current posture.")
    end

    case server.last_audit_status
    when nil, ""
      warn(:audit, "Server audit", "#{server.name} has never been audited — run an audit before shipping")
    when "at_risk"
      age = server.audit_fresh? ? "" : " (graded #{server.last_audit_at&.to_date}; stale, and time is not evidence of a fix)"
      fail_row(:audit, "Server audit", "#{server.name} is at risk#{age} — #{at_risk_remedy(server)} before deploying")
    when "attention"
      warn(:audit, "Server audit", "#{server.name} needs attention: #{audit_findings(server)}")
    when "secure"
      ok(:audit, "Server audit", "#{server.name} secure (audited #{server.last_audit_at.to_date})")
    else
      warn(:audit, "Server audit",
           "#{server.name} audit state '#{server.last_audit_status}' is unrecognized — re-run the audit (not assuming secure)")
    end
  end

  def at_risk_remedy(server)
    server.offers_prepare? && !server.prepared? ? "use Prepare this server on its page" : "resolve findings"
  end

  # What the audit actually found, and where to read the full result. A grade
  # without its findings is a warning nobody can act on without a second trip.
  def audit_findings(server)
    findings = Array(server.last_audit_findings)
    found = if findings.empty?
              "the findings were not recorded with this grade (it predates findings being stored)"
    else
              findings.map { |f| "#{f['label']}: #{f['detail']}" }.join("; ")
    end
    "#{found} — re-run or read it with conductor_server action=audit server_id=#{server.id} " \
      "(audited #{server.last_audit_at&.to_date || 'on an unknown date'})"
  end

  # An image carries the source. Pushing it to a readable repository publishes
  # that source, and the deploy log looks identical either way — which is how a
  # public image stayed live without anyone choosing it.
  #
  # THIS ROW REPORTS; IT DOES NOT GATE. The gate is ImageVisibilityGate, inside the
  # deploy, at the moment the image is about to be pushed. What is shown here is
  # that gate's latest recorded verdict — so the row is never a :fail. A verdict
  # is a fact about the past: a repository made private an hour ago would stay
  # "public" here, block the very deploy that would re-check it, and leave Force as
  # the only way out. The deploy asks the registry itself, every time.
  def image_visibility_check
    unless @app.kamal?
      return skip(:image_visibility, "Image visibility",
                  "#{@app.deploy_method} app — Conductor pushes no image to a registry for this shape")
    end

    seen = @app.try(:image_visibility)
    if seen.blank?
      return skip(:image_visibility, "Image visibility",
                  "not checked yet — every deploy asks the registry just before it pushes, and " \
                  "stops if the image is public")
    end

    where = "#{seen["repository"]} on #{seen["registry"]}"
    asked = "as of #{checked_at(seen)}"
    unless about_current_destination?(seen)
      return skip(:image_visibility, "Image visibility",
                  "last checked for #{where}, which is not where this app pushes now — the next " \
                  "deploy asks the registry about the new destination before it pushes")
    end

    case seen["status"]
    when "private"
      ok(:image_visibility, "Image visibility", "#{seen["detail"]} (#{asked})")
    when "public"
      warn(:image_visibility, "Image visibility", public_detail(where, asked))
    else
      warn(:image_visibility, "Image visibility", "#{seen["detail"]} (#{asked})")
    end
  end

  def public_detail(where, asked)
    if ImageVisibilityGate.declared_public?(@app)
      "#{where} is PUBLIC, and #{PUBLIC_ACK} declares that deliberate — anyone can read this " \
        "image and the source inside it (#{asked})"
    else
      "#{where} was PUBLIC #{asked} — anyone could read the image and the source inside it. The " \
        "next deploy asks again and stops if it still is: make that repository private, or set " \
        "#{PUBLIC_ACK}=true if it is meant to be public"
    end
  end

  def checked_at(seen)
    Time.iso8601(seen["checked_at"].to_s).utc.strftime("%Y-%m-%d %H:%M UTC")
  rescue ArgumentError
    "an unrecorded time"
  end

  # A verdict names the repository it was given for, and that is checked rather
  # than assumed: change KAMAL_IMAGE_NAMESPACE and yesterday's "private" is about
  # a repository this app no longer pushes to. A grandfathered app's destination
  # is not Conductor's to derive, so its record is shown as recorded.
  def about_current_destination?(seen)
    return true unless @app.self_describing?

    config = KamalConfig.new(@app)
    seen["repository"] == config.image_repository && seen["registry"] == config.image_registry
  end

  def threads_check
    if @app.deploy_hold?
      fail_row(:threads, "Threads / hold",
               @app.deploy_hold_reason.presence || "deploy is on hold (a coordination thread is owed)")
    else
      ok(:threads, "Threads / hold", "no deploy hold set")
    end
  end

  def ok(key, label, detail)   = Check.new(key: key, label: label, status: :ok,   detail: detail)
  def warn(key, label, detail) = Check.new(key: key, label: label, status: :warn, detail: detail)
  def skip(key, label, detail) = Check.new(key: key, label: label, status: :skip, detail: detail)
  def fail_row(key, label, detail) = Check.new(key: key, label: label, status: :fail, detail: detail)
end
