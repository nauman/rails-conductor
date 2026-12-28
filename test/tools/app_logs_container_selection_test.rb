require "test_helper"

# RENDER THE SELECTION SHELL AND RUN IT against a fake `docker ps`.
#
# The defect this pins was reported from production: an operator chasing a failed
# WEB request on a multi-container app was handed the SCHEDULER container — job
# output only, no web requests — with no way to ask for another and nothing
# saying a web container existed. The old selection was "role=web label, else ANY container
# whose name starts with the slug, head -1", and a plain-docker deploy carries no
# kamal labels, so it returned whatever docker listed first.
class AppLogsContainerSelectionTest < ActiveSupport::TestCase
  setup do
    user = User.create!(email: "logs@example.com")
    @org = Organization.create_for(user, name: "Logs")
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.9", ssh_user: "deploy")
    @app = @org.apps.create!(name: "Acme", slug: "acme", server: @server, deploy_method: "kamal")
  end

  # `docker ps` lists newest first, which is why the scheduler won. The fake
  # reproduces that ordering deliberately.
  def with_fake_docker(names:, labelled: false)
    in_a_sandbox do |dir|
      bin = File.join(dir, "bin")
      FileUtils.mkdir_p(bin)
      listing = names.join("\n")
      File.write(File.join(bin, "docker"), <<~SH)
        #!/bin/sh
        if [ "$1" = "ps" ]; then
          case "$*" in
            *"label=conductor."*) ;;
            *"label=role="*)
              #{labelled ? 'role=$(printf "%s" "$*" | sed -n "s/.*label=role=\\\\([a-z]*\\\\).*/\\\\1/p"); printf "%s\\\\n" "#{listing}" | grep -- "-$role$" || true' : 'true'}
              ;;
            *"label=service="*) #{labelled ? %(printf '%s\\n' "#{listing}") : "true"} ;;
            *) printf '%s\\n' "#{listing}" ;;
          esac
          exit 0
        fi
        if [ "$1" = "logs" ]; then
          shift
          for a in "$@"; do last="$a"; done
          echo "LOGS FROM $last"
          exit 0
        fi
        exit 0
      SH
      FileUtils.chmod(0o755, File.join(bin, "docker"))
      yield bin, dir
    end
  end

  def render(role: nil, tail: 50)
    AppLogsTool.new(user: User.first).send(:command_for, @app, tail, role: role)
  end

  # The reported bug, as a test: scheduler listed first, web must still win.
  test "prefers the web container even when another is listed first" do
    with_fake_docker(names: %w[acme-scheduler acme-queue acme-web]) do |bin, _dir|
      out, _err, status = run_shell("PATH=#{bin}:$PATH sh -c #{Shellwords.escape(render)}")

      assert_equal 0, status
      assert_equal "acme-web", out.lines.first.strip,
                   "an operator asking for logs during an incident means the thing serving requests"
      assert_includes out, "LOGS FROM acme-web"
    end
  end

  test "a named role reads that container" do
    with_fake_docker(names: %w[acme-scheduler acme-queue acme-web]) do |bin, _dir|
      out, _err, _status = run_shell("PATH=#{bin}:$PATH sh -c #{Shellwords.escape(render(role: 'queue'))}")

      assert_equal "acme-queue", out.lines.first.strip
      assert_includes out, "LOGS FROM acme-queue"
    end
  end

  # Being shown one container while three run is how "no errors in the logs" gets
  # concluded from the wrong one.
  test "every running container is reported, not just the one read" do
    with_fake_docker(names: %w[acme-scheduler acme-queue acme-web]) do |bin, _dir|
      out, _err, _status = run_shell("PATH=#{bin}:$PATH sh -c #{Shellwords.escape(render)}")

      %w[acme-web acme-queue acme-scheduler].each do |name|
        assert_includes out, name, "#{name} should appear in the container listing"
      end
    end
  end

  # Falling back to a different container would let the reader believe they were
  # looking at the role they asked for.
  test "a role that is not running reports what is, rather than reading another" do
    with_fake_docker(names: %w[acme-scheduler acme-queue]) do |bin, _dir|
      out, _err, _status = run_shell("PATH=#{bin}:$PATH sh -c #{Shellwords.escape(render)}")

      assert_includes out, "__NO_MATCH__", "no web container means no read, not a substitute"
      assert_includes out, "acme-scheduler"
      assert_not_includes out, "LOGS FROM", "nothing may be tailed when the requested role is absent"
    end
  end

  test "no containers at all is distinct from a wrong role" do
    with_fake_docker(names: []) do |bin, _dir|
      out, _err, _status = run_shell("PATH=#{bin}:$PATH sh -c #{Shellwords.escape(render)}")

      assert_includes out, "__NO_CONTAINER__"
      assert_not_includes out, "__NO_MATCH__"
    end
  end

  # Kamal labels its containers; the label must still take precedence.
  test "the kamal role label is preferred over the name" do
    with_fake_docker(names: %w[acme-web acme-queue], labelled: true) do |bin, _dir|
      out, _err, _status = run_shell("PATH=#{bin}:$PATH sh -c #{Shellwords.escape(render)}")

      assert_equal "acme-web", out.lines.first.strip
    end
  end
  # The kamal path dropped `role` on the floor, so the MCP schema advertised a
  # capability that did nothing for every kamal-deployed app. Asserted on the
  # rendered command, because that is where the flag either is or is not.
  test "the kamal path passes the requested role through as --roles" do
    cmd = KamalCommand.new
    assert_includes cmd.app_logs(lines: 50, role: "queue"), "--roles queue"
    assert_includes cmd.app_logs(lines: 50), "app logs -n 50"
    assert_not_includes cmd.app_logs(lines: 50), "--roles",
                        "no role asked for means kamal's own default, not a guess"
  end

  # A docker deploy names its container app-<id>-r<n>-<sha> and labels it app-<id>.
  # Neither has the slug or a role in it, so an agent was told that nothing runs.
  test "a container that a docker deploy made is found by the app's own label" do
    @app.update_columns(deploy_method: "docker")
    in_a_sandbox do |dir|
      name = "#{@app.resource_key}-r1-abc123"
      FileUtils.mkdir_p("#{dir}/bin")
      File.write("#{dir}/bin/docker", <<~SH)
        #!/bin/sh
        case "$*" in
          *label=role=*) ;;
          *"label=service=#{@app.resource_key} "*) echo #{name} ;;
          ps*label=*) ;;
          ps*) printf 'acme-other-app\\n#{name}\\n' ;;
          logs*) echo "2026-01-01T00:00:00Z hello from node" ;;
        esac
      SH
      File.chmod(0o755, "#{dir}/bin/docker")
      out, = run_shell("PATH=#{dir}/bin:$PATH sh -c #{Shellwords.escape(render)}")
      assert_equal name, out.lines.first.strip
      assert_includes out, "hello from node"

      out, = run_shell("PATH=#{dir}/bin:$PATH sh -c #{Shellwords.escape(render(role: "web"))}")
      assert_equal name, out.lines.first.strip, "it is the web container, and says so in its label"

      out, = run_shell("PATH=#{dir}/bin:$PATH sh -c #{Shellwords.escape(render(role: "queue"))}")
      assert_match(/NO_MATCH/, out, "a role that was asked for is never answered with another container")
    end
  end
  # Kamal labels its containers with the slug, and Conductor with app-<id>. Both live in
  # service=, and a slug may be anything.
  test "an app whose slug looks like another app's key gets its own logs, both ways round" do
    other = @org.apps.create!(name: "Other", server: @server, deploy_method: "docker")
    kamal_named_like_it = [ "#{other.resource_key}-web-abc", { "service" => other.resource_key, "role" => "web" } ]
    deployed = [ "#{other.resource_key}-r1-abc", { "service" => other.resource_key, "role" => "web", "conductor.infra_revision" => "1" } ]

    assert_equal deployed.first, chosen_for(other, [ kamal_named_like_it, deployed ])
    assert_nil chosen_for(other, [ kamal_named_like_it ].map { |name, labels| [ "x-#{name}", labels ] })
    [ other.resource_key, "app" ].each do |slug|
      @app.update_columns(slug: slug)
      assert_nil chosen_for(@app, [ deployed ]), slug
    end
    assert_equal "app-web", chosen_for(@app, [ deployed, [ "app-web", {} ] ])
  end

  # `docker ps` puts the newest first, and that one is still being tried out.
  test "during a deploy the logs are those of the container that has the visitors" do
    @app.update_columns(deploy_method: "docker")
    labels = { "service" => @app.resource_key, "role" => "web", "conductor.infra_revision" => "1" }
    assert_equal "app-r1-old", chosen_for(@app, [ [ "app-r1-new", labels ], [ "app-r1-old", labels ] ])
  end

  test "a name that only starts like the app's is another app's" do
    @org.apps.create!(name: "Acme admin", slug: "acme-admin.v2", server: @server, deploy_method: "kamal")
    assert_nil chosen_for(@app, [ [ "acme-admin.v2-web", {} ] ])
    assert_equal "acme-web", chosen_for(@app, [ [ "acme-admin.v2-web", {} ], [ "acme-web", {} ] ])
    assert_equal "acme-adminxv2-web", chosen_for(@app, [ [ "acme-adminxv2-web", {} ] ])

    @app.update_columns(slug: "acme.co")
    assert_nil chosen_for(@app, [ [ "acmexco-web", {} ] ]), "a dot in a slug is a dot"

    [ "app", "app-12" ].each do |slug|
      @app.update_columns(slug: slug)
      assert_nil chosen_for(@app, [ [ "app-12-db", {} ] ], role: "db"), slug
    end
  end

  # The container the rendered shell reads, on a host with these [name, labels].
  def chosen_for(app, containers, role: nil)
    in_a_sandbox do |dir|
      File.write("#{dir}/docker", <<~SH)
        #!#{RbConfig.ruby}
        containers = #{containers.inspect}
        exit if ARGV[0] == "logs"
        ARGV.each_cons(2).select { |flag, _| flag == "--filter" }.each do |_, filter|
          key, value = filter.delete_prefix("label=").split("=", 2)
          containers.select! { |_, labels| value ? labels[key] == value : labels.key?(key) }
        end
        puts containers.map(&:first)
      SH
      File.chmod(0o755, "#{dir}/docker")
      shell = AppLogsTool.new(user: User.first).send(:command_for, app, 5, role: role)
      out, = run_shell("PATH=#{dir}:$PATH sh -c #{Shellwords.escape(shell)}")
      out.include?(AppLogsTool::NO_CONTAINER) || out.include?(AppLogsTool::NO_MATCH) ? nil : out.lines.first&.strip
    end
  end
end
