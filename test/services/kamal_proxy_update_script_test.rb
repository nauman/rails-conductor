require "test_helper"

# The update is a /bin/sh script that runs on the host with nobody watching, so
# these tests RUN it (ShellBehaviour) against a fake docker that keeps container
# state in files, and assert what the "host" holds afterwards: which container
# runs which image, whether the old one is kept, and what the status file says.
#
# The same script was also run against real Docker (v0.9.0 -> v0.10.5 -> v0.9.0
# and a forced rollback); see the PR. These tests cover the paths real Docker
# cannot be made to take on demand.
class KamalProxyUpdateScriptTest < ActiveSupport::TestCase
  FIXTURES = Rails.root.join("test/fixtures/files/kamal_proxy")
  OLD_ID = "sha256:aac2fd8757042eaaf5abd0e6646f581bf223a841ea576d5445b70bda7a4e4912".freeze
  RUN = "20261225000000-abc123".freeze

  def inspection(cmd: nil)
    container = FIXTURES.join("container.json").read
    if cmd
      parsed = JSON.parse(container)
      parsed.first["Config"]["Cmd"] = cmd
      container = parsed.to_json
    end
    out = [
      KamalProxyInspection::MARK_CONTAINER, container,
      KamalProxyInspection::MARK_IMAGE, FIXTURES.join("image.json").read,
      KamalProxyInspection::MARK_STATE, FIXTURES.join("state.json").read
    ].join("\n")
    KamalProxyInspection.parse(out)
  end

  def script(idle: nil, cmd: nil)
    KamalProxyUpdate.new(nil, inspection(cmd: cmd), ssh: Object.new, idle_timeout: idle,
                         timings: { start_delay: 0, verify_seconds: 2, rollback_seconds: 2, settle: 0 })
                    .plan("v0.10.5", run_id: RUN).script
  end

  OLD_CID = "8e13e196e8be799e7a0cf28f958ce509933529b46b2df74f255c1503657f14e8".freeze

  NEW_STATE = "newcid basecamp/kamal-proxy:v0.10.5 true".freeze

  # A docker that answers the commands the script uses, by name OR id. Each
  # container is $FAKE/id.<id> holding "<name> <image> <running>"; every call is
  # appended to $FAKE/calls. Flags (files in $FAKE) make a step misbehave.
  FAKE_DOCKER = <<~'SH'.freeze
    #!/bin/sh
    F="$FAKE"; echo "$*" >> "$F/calls"
    find() {
      [ -f "$F/id.$1" ] && { echo "$1"; return 0; }
      for f in "$F"/id.*; do
        [ -f "$f" ] || continue
        [ "$(awk '{print $1}' "$f")" = "$1" ] && { echo "${f##*/id.}"; return 0; }
      done
      return 1
    }
    fld() { awk -v n="$2" '{ print $n }' "$F/id.$1"; }
    set_fld() { awk -v n="$2" -v v="$3" '{ $n = v; print }' "$F/id.$1" > "$F/tmp" && mv "$F/tmp" "$F/id.$1"; }
    case "$1" in
      inspect)
        if [ "$2" = -f ]; then
          id=$(find "$4") || exit 1
          case "$3" in
            *Id*Image*Running*) echo "$id $(fld "$id" 2) $(fld "$id" 3)" ;;
            *Id*Config.Image*) echo "$id $(fld "$id" 2)" ;;
            *Running*Name*) echo "$(fld "$id" 3) /$(fld "$id" 1)" ;;
            *Labels*) echo "" ;;
            *Name*) echo "/$(fld "$id" 1)" ;;
            *Id*) echo "$id" ;;
            *Running*) fld "$id" 3 ;;
          esac
        else
          find "$2" >/dev/null || exit 1
        fi ;;
      pull) [ -f "$F/pull_fails" ] && exit 1
            if [ -f "$F/changed_during_pull" ]; then id=$(find kamal-proxy); mv "$F/id.$id" "$F/id.othercid"; fi
            exit 0 ;;
      image) echo sha256:new ;;
      run) [ -f "$F/help_fails" ] && exit 2; exit 0 ;;
      stop) id=$(find "$4") || exit 1
            [ -f "$F/stop_fails_hard" ] && exit 1
            set_fld "$id" 3 false
            [ -f "$F/stop_answer_lost" ] && exit 1
            exit 0 ;;
      rename) id=$(find "$2") || exit 1
              [ -f "$F/rename_fails" ] && exit 1
              find "$3" >/dev/null && exit 1
              set_fld "$id" 1 "$3" ;;
      create) [ -f "$F/create_fails" ] && exit 1
              find "$3" >/dev/null && exit 1
              echo "$3 basecamp/kamal-proxy:v0.10.5 false" > "$F/id.newcid"; echo newcid ;;
      network) exit 0 ;;
      start) id=$(find "$2") || exit 1
             case "$(fld "$id" 2)" in sha256:*) [ -f "$F/old_start_fails" ] && exit 1;; esac
             set_fld "$id" 3 true ;;
      exec) id=$(find "$2") || exit 1
            printf '\033[3;94mService\033[0m  \033[3;94mHost\033[0m\n'
            if [ "$id" = newcid ]; then
              [ -f "$F/new_lists_nothing" ] && exit 0
              [ -f "$F/new_lists_lookalikes" ] && { printf 'app1-web-old a.test\napp2-web-old b.test\ndown-web down.test\n'; exit 0; }
            fi
            printf '\033[1;34mapp1-web\033[0m a.test\napp2-web b.test\ndown-web down.test\n' ;;
      rm) [ "$2" = -f ] && shift; id=$(find "$2") || exit 1; rm -f "$F/id.$id" ;;
    esac
  SH

  # Hosts answer 200 while a running container named kamal-proxy exists.
  FAKE_CURL = <<~'SH'.freeze
    #!/bin/sh
    F="$FAKE"
    for a in "$@"; do case "$a" in *.test*) host=$a;; esac; done
    # Without --noproxy the probe would reach an outbound proxy instead: it
    # answers 403 to everything, before and after, and proves nothing.
    case " $* " in *" --noproxy "*) ;; *) echo 403; exit 0;; esac
    case "$host" in *down*) echo 503; exit 0;; esac
    st=$(awk '$1 == "kamal-proxy"' "$F"/id.* 2>/dev/null)
    case "$st" in *" true") ;; *) echo 000; exit 7;; esac
    case "$st" in *v0.10.5*)
      [ -f "$F/new_serves_nothing" ] && { echo 000; exit 7; }
      [ -f "$F/new_serves_404" ] && { echo 404; exit 0; }
      [ -f "$F/new_stalls" ] && { echo 200; exit 28; }
      if [ -f "$F/new_flaps" ]; then
        n=$(( $(cat "$F/hits" 2>/dev/null || echo 0) + 1 )); echo $n > "$F/hits"
        [ $n -gt 4 ] && { echo 000; exit 7; }
      fi
    esac
    echo 200
  SH

  # kamal: the ~/.kamal/proxy files the host starts with: :pinned (image_version
  # v0.9.0), :both (plus a run_command), :dir (the folder, no files), :none.
  def with_host(flags: [], lock_held: false, without: [], proxy_state: "#{OLD_CID} #{OLD_ID} true", idle: nil, kamal: :pinned, cmd: nil)
    in_a_sandbox do |dir|
      fake = File.join(dir, "fake")
      bin = File.join(dir, "bin")
      home = File.join(dir, "home")
      kdir = File.join(home, ".kamal/proxy")
      FileUtils.mkdir_p([ fake, bin, File.join(home, KamalProxyUpdate::WORK_DIR) ])
      FileUtils.mkdir_p(kdir) unless kamal == :none
      cid, image, running = proxy_state.split
      File.write(File.join(fake, "id.#{cid}"), "kamal-proxy #{image} #{running}")
      File.write(File.join(kdir, "image_version"), "v0.9.0\n") if %i[pinned both].include?(kamal)
      File.write(File.join(kdir, "run_command"), "kamal-proxy run --debug\n") if kamal == :both
      flags.each { |f| FileUtils.touch(File.join(fake, f)) }

      write_tool = lambda do |name, body|
        next if without.include?(name)

        File.write(File.join(bin, name), body)
        File.chmod(0o755, File.join(bin, name))
      end
      write_tool.call("docker", FAKE_DOCKER)
      write_tool.call("curl", FAKE_CURL)
      write_tool.call("flock", lock_held ? "#!/bin/sh\nexit 1\n" : "#!/bin/sh\nexit 0\n")
      write_tool.call("timeout", "#!/bin/sh\nshift\nexec \"$@\"\n")
      %w[date sleep grep cat mv rm cp sed awk printf tail].each do |t|
        real = `command -v #{t}`.strip
        File.symlink(real, File.join(bin, t)) if real.present? && !without.include?(t)
      end

      path = File.join(home, KamalProxyUpdate::WORK_DIR, "#{RUN}.sh")
      File.write(path, script(idle: idle, cmd: cmd))
      out, err, code = run_shell("/bin/sh #{path}", env: { "PATH" => bin, "HOME" => home, "FAKE" => fake })

      status = File.read(File.join(home, KamalProxyUpdate::WORK_DIR, "#{RUN}.status"))
      host = {
        code: code, out: out, err: err, status: status,
        result: status[/^result=(.*)$/, 1],
        proxy: proxy_state_of(fake),
        prev_kept: Dir[File.join(fake, "id.*")].any? { |f| File.read(f).start_with?("kamal-proxy-conductor-prev-") },
        calls: (File.read(File.join(fake, "calls")) rescue ""),
        kamal_version: (File.read(File.join(kdir, "image_version")).strip rescue nil),
        kamal_run: (File.read(File.join(kdir, "run_command")).strip rescue nil),
        home: home
      }
      yield host
    end
  end

  test "a good update leaves the new image running, the old container gone, Kamal's pin moved" do
    with_host do |h|
      assert_equal 0, h[:code], h[:out] + h[:err]
      assert_equal "succeeded", h[:result]
      assert_equal NEW_STATE, h[:proxy]
      assert_not h[:prev_kept]
      assert_equal "v0.10.5", h[:kamal_version]
      assert_match(/^outage_ms=\d+$/, h[:status])
      assert_match(/^before=a\.test http 200$/, h[:status])
    end
  end

  test "the image is pulled and checked before anything is stopped" do
    with_host do |h|
      calls = h[:calls].lines
      pull = calls.index { |l| l.start_with?("pull") }
      help = calls.index { |l| l.start_with?("run --rm") }
      stop = calls.index { |l| l.start_with?("stop") }
      assert pull < help && help < stop, h[:calls]
      assert_match(/kamal-proxy run --help/, calls[help])
    end
  end

  test "a failed pull stops nothing" do
    with_host(flags: %w[pull_fails]) do |h|
      assert_equal 4, h[:code]
      assert_equal "failed_before_stop", h[:result]
      assert_equal "#{OLD_CID} #{OLD_ID} true", h[:proxy]
      assert_no_match(/^stop/, h[:calls])
    end
  end

  test "an image that rejects the run command stops nothing" do
    with_host(flags: %w[help_fails]) do |h|
      assert_equal "failed_before_stop", h[:result]
      assert_equal "#{OLD_CID} #{OLD_ID} true", h[:proxy]
      assert_no_match(/^stop/, h[:calls])
    end
  end

  test "routes that do not come back send it back to the old container, verified" do
    with_host(flags: %w[new_lists_nothing]) do |h|
      assert_equal 5, h[:code], h[:out]
      assert_equal "rolled_back", h[:result]
      assert_equal "#{OLD_CID} #{OLD_ID} true", h[:proxy], "the very container that was running must be running again"
      assert_not h[:prev_kept]
      assert_equal "v0.9.0", h[:kamal_version], "Kamal's pin must not move when the update did not"
    end
  end

  test "a host that answered before and not after sends it back" do
    with_host(flags: %w[new_serves_nothing]) do |h|
      assert_equal "rolled_back", h[:result]
      assert_equal "#{OLD_CID} #{OLD_ID} true", h[:proxy]
    end
  end

  test "a new container that will not start sends it back" do
    with_host(flags: %w[create_fails]) do |h|
      assert_equal "rolled_back", h[:result]
      assert_equal "#{OLD_CID} #{OLD_ID} true", h[:proxy]
    end
  end

  test "going back that fails is reported as rollback_failed, never as a plain failure" do
    with_host(flags: %w[new_lists_nothing old_start_fails]) do |h|
      assert_equal 6, h[:code]
      assert_equal "rollback_failed", h[:result]
      assert_match(/could not be verified/, h[:status])
    end
  end

  test "a container that changed since the plan is refused untouched" do
    with_host(proxy_state: "othercid #{OLD_ID} true") do |h|
      assert_equal 3, h[:code]
      assert_equal "refused", h[:result]
      assert_match(/not the container the plan was made from/, h[:status])
      assert_equal "othercid #{OLD_ID} true", h[:proxy]
      assert_no_match(/^(pull|stop|rename|create)/, h[:calls])
    end
  end

  test "another update holding the lock is refused untouched" do
    with_host(lock_held: true) do |h|
      assert_equal 3, h[:code]
      assert_equal "refused", h[:result]
      assert_equal "#{OLD_CID} #{OLD_ID} true", h[:proxy]
      assert_equal "", h[:calls]
    end
  end

  test "a missing curl is refused before anything is touched" do
    with_host(without: %w[curl]) do |h|
      assert_equal "refused", h[:result]
      assert_match(/curl is not installed/, h[:status])
      assert_equal "#{OLD_CID} #{OLD_ID} true", h[:proxy]
    end
  end

  test "a host already failing before the update does not block it" do
    insp = inspection
    insp.routes << KamalProxyInspection::Route.new(service: "down-web", hosts: [ "down.test" ], tls: false, paths: [ "/" ], targets: 0)
    s = KamalProxyUpdate.new(nil, insp, ssh: Object.new, timings: { start_delay: 0, verify_seconds: 2, rollback_seconds: 2, settle: 0 })
                        .plan("v0.10.5", run_id: RUN).script
    stub_script(s) do
      with_host do |h|
        assert_equal "succeeded", h[:result], h[:out]
        assert_match(/^before=down\.test http 503$/, h[:status])
      end
    end
  end

  test "a proxy recreated while the image was pulled is never stopped" do
    with_host(flags: %w[changed_during_pull]) do |h|
      assert_equal "refused", h[:result]
      assert_match(/changed while the image was pulled/, h[:status])
      assert_no_match(/^(stop|rename|create)/, h[:calls])
    end
  end

  test "a stop whose answer was lost brings the old proxy back and proves it" do
    with_host(flags: %w[stop_answer_lost]) do |h|
      assert_equal "rolled_back", h[:result], h[:out]
      assert_equal "#{OLD_CID} #{OLD_ID} true", h[:proxy]
    end
  end

  test "a stop that failed and an old proxy that will not start is URGENT, not a plain failure" do
    with_host(flags: %w[stop_answer_lost old_start_fails]) do |h|
      assert_equal "rollback_failed", h[:result]
      parsed = KamalProxyUpdate.parse_status("#{h[:status]}alive=no\n__LOG__\n")
      assert parsed[:urgent]
    end
  end

  test "lookalike service names do not count as the routes coming back" do
    with_host(flags: %w[new_lists_lookalikes]) do |h|
      assert_equal "rolled_back", h[:result]
    end
  end

  test "a host that turns into a 404 counts as lost" do
    with_host(flags: %w[new_serves_404]) do |h|
      assert_equal "rolled_back", h[:result]
    end
  end

  test "a missing timeout is refused before anything is touched" do
    with_host(without: %w[timeout]) do |h|
      assert_equal "refused", h[:result]
      assert_match(/timeout is not installed/, h[:status])
    end
  end

  test "a proxy that sends headers and then stalls does not count as answering" do
    with_host(flags: %w[new_stalls]) do |h|
      assert_equal "rolled_back", h[:result]
    end
  end

  test "a failed rename after a good stop restarts the very container it stopped" do
    with_host(flags: %w[rename_fails]) do |h|
      assert_equal "rolled_back", h[:result], h[:out]
      assert_equal "#{OLD_CID} #{OLD_ID} true", h[:proxy]
    end
  end

  test "nothing answering before the update is refused, since it could not be verified" do
    insp = inspection
    insp.routes.replace([ KamalProxyInspection::Route.new(service: "down-web", hosts: [ "down.test" ], tls: false, paths: [ "/" ], targets: 0) ])
    s = KamalProxyUpdate.new(nil, insp, ssh: Object.new, timings: { start_delay: 0, verify_seconds: 2, rollback_seconds: 2, settle: 0 })
                        .plan("v0.10.5", run_id: RUN).script
    stub_script(s) do
      with_host do |h|
        assert_equal "refused", h[:result]
        assert_match(/no host answered/, h[:status])
        assert_no_match(/^(pull|stop)/, h[:calls])
      end
    end
  end

  test "a new proxy that answers once and then falls over still goes back" do
    with_host(flags: %w[new_flaps]) do |h|
      assert_equal "rolled_back", h[:result], h[:out]
      assert_match(/stopped answering a few seconds after/, h[:status])
      assert_equal "#{OLD_CID} #{OLD_ID} true", h[:proxy]
    end
  end

  test "the new container carries this run's label, so only it can be removed as ours" do
    with_host do |h|
      assert_match(/create .*--label io\.conductor\.proxy-update=#{RUN} /, h[:calls])
    end
  end

  test "an idle timeout goes on the new container, is checked before the stop, and is kept for a Kamal reboot" do
    with_host(idle: 905) do |h|
      assert_equal "succeeded", h[:result], h[:out]
      calls = h[:calls].lines
      help = calls.index { |l| l.start_with?("run --rm") }
      stop = calls.index { |l| l.start_with?("stop") }
      assert help < stop
      assert_match(/kamal-proxy run --idle-timeout=905s --help/, calls[help])
      assert_match(/^create .* kamal-proxy run --idle-timeout=905s$/, h[:calls])
      assert_equal "v0.10.5", h[:kamal_version]
      assert_equal "kamal-proxy run --idle-timeout=905s", h[:kamal_run]
      assert_match(/^kamal_files=updated$/, h[:status])
    end
  end

  test "an idle timeout writes Kamal's version too when it had none, so a reboot cannot pair the flag with v0.9.0" do
    with_host(idle: 905, kamal: :dir) do |h|
      assert_equal "succeeded", h[:result], h[:out]
      assert_equal "v0.10.5", h[:kamal_version]
      assert_equal "kamal-proxy run --idle-timeout=905s", h[:kamal_run]
    end
  end

  test "an image that rejects the idle timeout stops nothing and leaves Kamal's files alone" do
    with_host(idle: 905, kamal: :both, flags: %w[help_fails]) do |h|
      assert_equal "failed_before_stop", h[:result]
      assert_equal "#{OLD_CID} #{OLD_ID} true", h[:proxy]
      assert_no_match(/^stop/, h[:calls])
      assert_equal "v0.9.0", h[:kamal_version]
      assert_equal "kamal-proxy run --debug", h[:kamal_run]
    end
  end

  test "going back starts the old container unchanged and puts Kamal's files back as they were" do
    with_host(idle: 905, kamal: :both, flags: %w[new_flaps]) do |h|
      assert_equal "rolled_back", h[:result], h[:out]
      assert_equal "#{OLD_CID} #{OLD_ID} true", h[:proxy]
      assert_equal 1, h[:calls].lines.count { |l| l.start_with?("create") }, "only the new container is ever created"
      assert_equal "v0.9.0", h[:kamal_version]
      assert_equal "kamal-proxy run --debug", h[:kamal_run]
    end
  end

  test "with no Kamal folder on the host the update still succeeds and says the setting will not survive a reboot" do
    with_host(idle: 905, kamal: :none) do |h|
      assert_equal "succeeded", h[:result], h[:out]
      assert_match(/^kamal_files=absent$/, h[:status])
      assert_nil h[:kamal_run]
    end
  end

  test "a run command with shell syntax is carried as text, never run, and not written for Kamal" do
    cmd = [ "kamal-proxy", "run", "--debug=$(echo x > \"$HOME/pwned\")\"`echo y > \"$HOME/pwned2\"`" ]
    with_host(idle: 905, kamal: :both, cmd: cmd) do |h|
      assert_equal "succeeded", h[:result], h[:out]
      assert_empty Dir.glob(File.join(h[:home], "pwned*")), "an argument was executed by the shell"
      assert_equal "kamal-proxy run --debug", h[:kamal_run], "an argument Kamal's file cannot carry leaves run_command alone"
    end
  end

  test "without an idle timeout the run command and Kamal's run_command file are untouched" do
    with_host(kamal: :both) do |h|
      assert_equal "succeeded", h[:result]
      assert_match(/^create .* kamal-proxy run$/, h[:calls])
      assert_equal "kamal-proxy run --debug", h[:kamal_run]
    end
  end

  private

  # "<id> <image> <running>" of the container named kamal-proxy, or nil.
  def proxy_state_of(fake)
    Dir[File.join(fake, "id.*")].each do |f|
      name, image, running = File.read(f).split
      return "#{File.basename(f).delete_prefix('id.')} #{image} #{running}" if name == "kamal-proxy"
    end
    nil
  end

  def stub_script(s)
    original = method(:script)
    define_singleton_method(:script) { |**| s }
    yield
  ensure
    define_singleton_method(:script, original)
  end
end
