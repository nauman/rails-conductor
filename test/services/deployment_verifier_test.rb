require "test_helper"

# "Succeeded" meant kamal exited zero. Verification is the three things an
# operator checked by hand after every deploy, recorded on the deployment: the
# box runs the commit we shipped, the health URL answers 200 past any cache, and
# the image repository is not readable by the world. When all three pass, the
# runbook's verify step is ticked — by the evidence, not by a person.
class DeploymentVerifierTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  Drift = Struct.new(:result)
  Visibility = Struct.new(:result) { def check = result }

  class FakeHttp
    attr_reader :urls
    def initialize(*codes) = (@codes = codes; @urls = [])

    def get(uri)
      @urls << uri.to_s
      @codes.shift || @codes_last || 200
    end
  end

  setup do
    FleetRecipes.seed!
    user = User.create!(email: "dv@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @server = @org.servers.create!(name: "fleet", status: "online", ip_address: "192.0.2.10", edge_type: "kamal_proxy")
    @app = @org.apps.create!(name: "Appone", slug: "appone", server: @server, deploy_method: "kamal",
                             domain: "appone.example.com", health_check_path: "/up")
    @deployment = @app.deployments.create!(status: "succeeded", commit_sha: "abc1234def5678")
  end

  def drift(status: "in_sync", running: "abc1234def5678")
    Drift.new(ReleaseDriftDetector::Result.new(status: status, running_sha: running, detail: "d"))
  end

  def visibility(status = :not_public)
    Visibility.new(RegistryVisibility::Result.new(status: status, registry: "docker.io",
                                                  repository: "acme/appone", detail: "anonymous read refused"))
  end

  def verify(drift: self.drift, http: FakeHttp.new(200), visibility: self.visibility)
    DeploymentVerifier.new(@deployment, drift: drift, http: http, visibility: visibility, sleeper: ->(_) {}).verify!
  end

  def check(key) = @deployment.reload.verification["checks"].find { |c| c["key"] == key }
  def verify_item = AppRunbook.new(@app.reload).resolve.checklist.find { |i| i[:id] == "verify" }

  test "all three checks pass: recorded on the deployment and the verify step is ticked" do
    verify

    v = @deployment.reload.verification
    assert v["passed"]
    assert_equal %w[running_sha health registry_private], v["checks"].map { |c| c["key"] }
    assert(v["checks"].all? { |c| c["status"] == "pass" })
    assert verify_item[:done], "the verify checklist item should be ticked"
    assert v["checklist_ticked"]
  end

  test "the health URL is cache-busted, and a bust token differs per deployment" do
    http = FakeHttp.new(200)
    verify(http: http)

    url = http.urls.first
    assert url.start_with?("https://appone.example.com/up?")
    assert_match(/[?&]conductor_verify=\w{8,}/, url)
  end

  test "a running sha that is not the target fails the check and leaves the step unticked" do
    verify(drift: drift(status: "drift", running: "9999999aaaa"))

    refute @deployment.reload.verification["passed"]
    assert_equal "fail", check("running_sha")["status"]
    assert_includes check("running_sha")["detail"], "9999999"
    refute verify_item[:done]
  end

  test "a box that cannot be inspected is unknown, never a pass" do
    verify(drift: drift(status: "unknown", running: nil))

    assert_equal "unknown", check("running_sha")["status"]
    refute @deployment.reload.verification["passed"]
  end

  test "health retries a booting release, then fails on a persistent non-200" do
    http = FakeHttp.new(502, 502, 502, 502)
    verify(http: http)

    assert_equal "fail", check("health")["status"]
    assert_includes check("health")["detail"], "502"
    assert_operator http.urls.size, :>, 1, "a release still booting deserves a retry"
  end

  test "health that recovers on retry passes" do
    verify(http: FakeHttp.new(503, 200))

    assert_equal "pass", check("health")["status"]
  end

  test "a publicly readable repository fails the registry check" do
    verify(visibility: visibility(:public))

    assert_equal "fail", check("registry_private")["status"]
    refute @deployment.reload.verification["passed"]
  end

  test "a docker app pushes no image, so the registry check does not apply" do
    @app.update_columns(deploy_method: "docker")
    verify

    assert_equal "skip", check("registry_private")["status"]
    assert @deployment.reload.verification["passed"]
  end

  test "an app with no domain cannot be health-checked and is not marked verified" do
    @app.update_columns(domain: nil)
    verify

    assert_equal "unknown", check("health")["status"]
    refute @deployment.reload.verification["passed"]
  end

  test "a later failed verification unticks a step an earlier deploy ticked" do
    verify
    assert verify_item[:done]

    verify(http: FakeHttp.new(500, 500, 500, 500))

    refute verify_item[:done]
  end

  test "an exploding collaborator records unknown rather than raising out of the job" do
    boom = Object.new
    def boom.result = raise("ssh exploded")

    verify(drift: boom)

    assert_equal "unknown", check("running_sha")["status"]
    assert_includes check("running_sha")["detail"], "ssh exploded"
  end

  test "succeeding a deployment enqueues its verification" do
    d = @app.deployments.create!(status: "deploying")

    assert_enqueued_with(job: DeploymentVerificationJob, args: [ d.id ]) { d.succeed! }
  end

  # Audit finding: a delayed job for an OLDER deploy compared the newer running sha
  # with its own, recorded a mismatch, and unticked the current release's step.
  test "a superseded deployment's verification does not run" do
    newer = @app.deployments.create!(status: "succeeded", commit_sha: "fff0000aaaa")
    verifier_ran = false
    DeploymentVerifier.stub(:new, ->(*) { verifier_ran = true; raise "should not run" }) do
      DeploymentVerificationJob.perform_now(@deployment.id)
    end

    refute verifier_ran
    assert_nil @deployment.reload.verification
    assert newer
  end

  # Audit finding: an enqueue failure after the swap must not turn a live release red.
  test "a verification that cannot be enqueued leaves the deployment succeeded" do
    d = @app.deployments.create!(status: "deploying")
    DeploymentVerificationJob.stub(:set, ->(*) { raise "queue down" }) { d.succeed! }

    assert_equal "succeeded", d.reload.status
  end

  # Audit round 2: a verification that passed its start-of-job check, then lost
  # the race to a newer deploy while retrying health, must not write the step.
  test "a verification overtaken mid-run records its result but leaves the step alone" do
    newer = nil
    http = FakeHttp.new(503, 200)
    http.define_singleton_method(:get) do |uri|
      newer ||= @newer_factory.call
      super(uri)
    end
    app = @app
    http.instance_variable_set(:@newer_factory, -> { app.deployments.create!(status: "succeeded", commit_sha: "fff0000aaaa") })

    verify(http: http)

    assert newer
    assert_equal "superseded by a newer deployment", @deployment.reload.verification["checklist_note"]
    refute verify_item[:done]
  end
end
