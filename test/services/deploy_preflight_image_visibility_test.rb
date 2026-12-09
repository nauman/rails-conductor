require "test_helper"

# The preflight row for image visibility REPORTS; it does not gate, and it does
# not ask. The gate is ImageVisibilityGate, inside the deploy. This row shows the
# verdict that gate last recorded, so an app page can say who could read the
# image without a registry round trip on every render.
class DeployPreflightImageVisibilityTest < ActiveSupport::TestCase
  setup do
    user = User.create!(email: "pfv@example.com")
    @org = Organization.create_for(user, name: "PFV")
    @key = SshKey.create!(name: "k", private_key: valid_private_key, organization: @org)
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "192.0.2.40",
                                   ssh_key: @key, ssh_user: "deploy",
                                   last_audit_status: "secure", last_audit_at: Time.current)
    @app = @org.apps.create!(name: "Vis", slug: "vis", server: @server, status: "stopped",
                             deploy_method: "kamal", repository_url: "https://github.com/x/y")
    @app.seed_applications.create!(status: "succeeded", applied_at: Time.current)
    @app.env_variables.create!(key: "KAMAL_REGISTRY_USERNAME", value: "anorg")
  end

  def record(status, repository: "anorg/vis", registry: "docker.io", detail: "the registry said so")
    @app.record_image_visibility!(
      RegistryVisibility::Result.new(status: status, registry: registry, repository: repository, detail: detail)
    )
  end

  def preflight = DeployPreflight.new(@app.reload).check
  def row = preflight.checks.find { |c| c.key == :image_visibility }

  test "before any deploy has asked, the row says so instead of reporting a green it has not earned" do
    assert_equal :skip, row.status
    assert_match(/not checked yet/, row.detail)
  end

  test "a recorded private verdict is ok, and says when it was true" do
    travel_to Time.utc(2026, 12, 10, 9, 30) do
      record(:private)

      assert_equal :ok, row.status
      assert_match(/as of 2026-12-10 09:30 UTC/, row.detail)
    end
  end

  # NEVER A FAIL. A recorded verdict is a fact about the past: a repository made
  # private since would keep reading "public" here, block the deploy that would
  # re-check it, and leave Force — which skips every other gate — as the way out.
  test "a recorded public verdict warns, names the repository, and never blocks the trigger" do
    record(:public)

    assert_equal :warn, row.status
    assert_match(/anorg\/vis on docker.io was PUBLIC/, row.detail)
    assert_match(/next deploy asks again/, row.detail)
    assert_not preflight.blocked?
  end

  test "a deliberately public image is reported as deliberate" do
    record(:public)
    @app.env_variables.create!(key: "IMAGE_MAY_BE_PUBLIC", value: "true")

    assert_equal :warn, row.status
    assert_match(/declares that deliberate/, row.detail)
  end

  test "an unpublished or unknown verdict warns with the registry's own words" do
    %i[unpublished unknown].each do |status|
      record(status, detail: "the registry said #{status}")

      assert_equal :warn, row.status
      assert_match(/the registry said #{status}/, row.detail)
    end
  end

  # A verdict outlives the namespace it was given for. Yesterday's "private" must
  # not vouch for a repository this app only started pushing to today.
  test "a verdict about a repository the app no longer pushes to vouches for nothing" do
    record(:private)
    @app.env_variables.create!(key: "KAMAL_IMAGE_NAMESPACE", value: "neworg")

    assert_equal :skip, row.status
    assert_match(/anorg\/vis on docker.io, which is not where this app pushes now/, row.detail)
  end

  test "a native app has no image to publish" do
    @app.update_columns(deploy_method: "native")

    assert_equal :skip, row.status
  end

  # The trigger is a web request and a webhook. It must not wait on a registry,
  # and it does not need to: the deploy it starts asks for itself.
  test "requesting a deploy asks the registry nothing" do
    asked = false
    RegistryVisibility.stub(:new, ->(*, **) { asked = true }) do
      _deployment, status, = @app.start_deployment!(commit_sha: "abc1234")

      assert_equal :started, status
    end

    assert_not asked
  end
end
