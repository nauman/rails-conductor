require "test_helper"

class KamalProxyToolsTest < ActiveSupport::TestCase
  FIXTURES = Rails.root.join("test/fixtures/files/kamal_proxy")

  setup do
    @user = User.create!(email: "proxy@example.com", admin: true)
    @org = Organization.create_for(@user, name: "Proxy")
    key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.9", ssh_key: key)
  end

  # Replace an instance method for the block, then put the original back.
  def stub_any_instance(klass, name, impl)
    original = klass.instance_method(name)
    klass.define_method(name, &impl)
    yield
  ensure
    klass.define_method(name, original)
  end

  def inspection(state: FIXTURES.join("state.json").read)
    KamalProxyInspection.parse([
      KamalProxyInspection::MARK_CONTAINER, FIXTURES.join("container.json").read,
      KamalProxyInspection::MARK_IMAGE, FIXTURES.join("image.json").read,
      KamalProxyInspection::MARK_STATE, state
    ].join("\n"))
  end

  # No earlier run on the host unless a test says so; never real SSH.
  def with_inspection(result = inspection, previous: { ok: false, error: "no proxy update has run" }, &block)
    KamalProxyUpdate.stub(:status, ->(*, **) { previous }) do
      KamalProxyInspection.stub(:new, ->(*) { Struct.new(:call).new(result) }, &block)
    end
  end

  def call(input) = ConductorServerTool.new(user: @user).call(input.merge("server_id" => @server.id))

  test "proxy_inspect reports the container and routes and starts nothing" do
    with_inspection do
      stub_any_instance(KamalProxyUpdate, :start!, ->(*) { flunk "inspect must not start anything" }) do
        out = call("action" => "proxy_inspect")
        assert out.success?, out.error
        assert_equal "basecamp/kamal-proxy:v0.9.0", out.value[:image]
        assert_equal %w[a.test www.a.test b.test], out.value[:hosts]
        assert out.value[:reproducible]
      end
    end
  end

  test "proxy_update without confirm returns the plan and changes nothing" do
    with_inspection do
      stub_any_instance(KamalProxyUpdate, :start!, ->(*) { flunk "a bare call must not start the update" }) do
        out = call("action" => "proxy_update", "version" => "v0.10.5")
        assert out.success?, out.error
        assert_equal "plan", out.value[:status]
        assert_equal "basecamp/kamal-proxy:v0.10.5", out.value[:to]
        assert_includes out.value[:hosts_checked], "https://b.test"
        assert_match(/--volume kamal-proxy-config:/, out.value[:create_command])
      end
    end
  end

  test "proxy_update with confirm starts the host-side update and hands back a run_id" do
    started = nil
    with_inspection do
      stub_any_instance(KamalProxyUpdate, :start!, ->(plan) { started = plan; [ :started, "started" ] }) do
        out = call("action" => "proxy_update", "version" => "v0.10.5", "confirm" => true)
        assert out.success?, out.error
        assert_equal "started", out.value[:status]
        assert_equal started.run_id, out.value[:run_id]
        assert_match(/proxy_update_status/, out.value[:next_step])
      end
    end
  end

  test "a launch that was sent but not confirmed is reported as uncertain, never as nothing changed" do
    with_inspection do
      stub_any_instance(KamalProxyUpdate, :start!, ->(_plan) { [ :uncertain, "ssh dropped" ] }) do
        out = call("action" => "proxy_update", "version" => "v0.10.5", "confirm" => true)
        assert out.success?
        assert_equal "uncertain", out.value[:status]
        assert out.value[:run_id].present?
        assert_match(/MAY be running/, out.value[:next_step])
      end
    end
  end

  test "proxy_update will not start while an earlier run has no result" do
    unfinished = { ok: true, run_id: "20261225000000-aaaaaa", finished: false, meaning: "still running (phase verifying)" }
    with_inspection(previous: unfinished) do
      stub_any_instance(KamalProxyUpdate, :start!, ->(*) { flunk "must not start over an unfinished run" }) do
        out = call("action" => "proxy_update", "version" => "v0.10.5", "confirm" => true)
        assert_equal "refused", out.value[:status]
        assert_match(/has not finished/, out.value[:refusals].join)
      end
    end
  end

  test "proxy_update will not start when the earlier runs cannot be read" do
    with_inspection(previous: { ok: false, error: "SSH error: connection reset" }) do
      stub_any_instance(KamalProxyUpdate, :start!, ->(*) { flunk "must not start blind" }) do
        out = call("action" => "proxy_update", "version" => "v0.10.5", "confirm" => true)
        assert_equal "refused", out.value[:status]
        assert_match(/status unreadable/, out.value[:refusals].join)
      end
    end
  end

  test "proxy_update refuses an unreproducible container even with confirm" do
    insp = inspection
    insp.spec.unsupported << "Privileged is set"
    with_inspection(insp) do
      stub_any_instance(KamalProxyUpdate, :start!, ->(*) { flunk "must not start" }) do
        out = call("action" => "proxy_update", "version" => "v0.10.5", "confirm" => true)
        assert_equal "refused", out.value[:status]
        assert out.value[:refusals].any? { |r| r.include?("Privileged") }
      end
    end
  end

  test "proxy_update with an idle timeout shows it in the plan, on the new container only" do
    with_inspection do
      out = call("action" => "proxy_update", "version" => "v0.10.5", "idle_timeout" => 905)
      assert out.success?, out.error
      v = out.value
      assert_equal "plan", v[:status]
      assert_match(/kamal-proxy run --idle-timeout\\?=905s\z/, v[:create_command])
      assert_match(/^905s/, v[:idle_timeout][:new_container])
      assert_match(/unchanged/, v[:idle_timeout][:old_container])
      assert_match(/kamal deploy .* stays/, v[:idle_timeout][:how_long_it_lasts].join("\n"))
      assert_match(/--idle-timeout=905s/, v[:steps].join("\n"))
    end
  end

  test "proxy_update accepts the idle timeout as digits and refuses anything else before touching the server" do
    with_inspection do
      assert_equal "plan", call("action" => "proxy_update", "version" => "v0.10.5", "idle_timeout" => "905").value[:status]
    end
    [ "905s", "15m", 29, 3601, "-5", "9.5", "905; rm -rf /", 905.0, "", " " ].each do |bad|
      KamalProxyInspection.stub(:new, ->(*) { flunk "must refuse #{bad.inspect} before inspecting" }) do
        out = call("action" => "proxy_update", "version" => "v0.10.5", "idle_timeout" => bad, "confirm" => true)
        assert_equal "refused", out.value[:status], bad.inspect
        assert_match(/whole number of seconds/, out.value[:refusals].join, bad.inspect)
      end
    end
  end

  test "proxy_update refuses a malformed version, the running version, and a running deployment" do
    with_inspection do
      stub_any_instance(KamalProxyUpdate, :start!, ->(*) { flunk "must not start" }) do
        assert_includes call("action" => "proxy_update", "version" => "latest", "confirm" => true).value[:refusals].join, "v0.10.5"
        assert_includes call("action" => "proxy_update", "version" => "v0.9.0", "confirm" => true).value[:refusals].join, "already running"

        app = @org.apps.create!(name: "Webby", slug: "webby", server: @server, deploy_method: "kamal",
                                repository_url: "https://github.com/x/y.git")
        app.deployments.create!(status: "deploying")
        assert_includes call("action" => "proxy_update", "version" => "v0.10.5", "confirm" => true).value[:refusals].join, "deployment is in progress"
      end
    end
  end

  test "proxy_update_status rejects a run_id that is not one" do
    out = call("action" => "proxy_update_status", "run_id" => "../../etc")
    assert_not out.success?
    assert_match(/run_id looks like/, out.error)
  end

  test "status parsing: a result is final, and a dead process mid-swap is urgent" do
    done = KamalProxyUpdate.parse_status("run_id=r\nphase=verifying\noutage_ms=640\nresult=succeeded\ndetail=ok\nalive=no\n__LOG__\nline\n")
    assert done[:finished]
    assert_equal 640, done[:outage_ms]
    assert_not done[:urgent]

    stuck = KamalProxyUpdate.parse_status("run_id=r\npid=42\nphase=starting\nalive=no\n__LOG__\n")
    assert_not stuck[:finished]
    assert stuck[:urgent]
    assert_match(/URGENT/, stuck[:meaning])

    running = KamalProxyUpdate.parse_status("run_id=r\nphase=pulling\nalive=yes\n__LOG__\n")
    assert_not running[:urgent]
    assert_equal "still running (phase pulling)", running[:meaning]

    no_pid = KamalProxyUpdate.parse_status("run_id=r\nphase=starting\nalive=no\n__LOG__\n")
    assert no_pid[:urgent], "a lost pid line must not turn a dead mid-swap run into 'never started'"

    cut = KamalProxyUpdate.parse_status("run_id=r\npid=1\nphase=rolling_back\nresult=rollback_fai\nalive=no\n__LOG__\n")
    assert cut[:urgent]
    assert_not cut[:finished]

    never = KamalProxyUpdate.parse_status("run_id=r\nphase=queued\nalive=no\n__LOG__\n")
    assert_not never[:urgent]
    assert_match(/never started/, never[:meaning])

    hung = KamalProxyUpdate.parse_status("run_id=r\npid=42\nphase=starting\nphase_at=1000\nalive=yes\nnow=2000\n__LOG__\n")
    assert hung[:urgent]

    calm = KamalProxyUpdate.parse_status("run_id=r\npid=42\nphase=pulling\nphase_at=1000\nalive=yes\nnow=2000\n__LOG__\n")
    assert_not calm[:urgent], "a slow pull stops nothing and is not urgent"

    failed = KamalProxyUpdate.parse_status("run_id=r\nphase=rolling_back\nresult=rollback_failed\nalive=no\n__LOG__\n")
    assert failed[:urgent]
  end

  test "proxy_update is owner-only; inspect and status are not read-only" do
    assert_equal :execute, ToolAuthorization.capability_for("conductor_server", "proxy_update")
    assert_nil ToolAuthorization.capability_for("conductor_server", "proxy_inspect")
    %w[proxy_inspect proxy_update proxy_update_status].each do |a|
      assert_not ToolAuthorization.read_only?("conductor_server", a)
      assert_includes ConductorServerTool::DEFINITION[:input_schema][:properties][:action][:enum], a
    end
  end
end
