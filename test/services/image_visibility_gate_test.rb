require "test_helper"

# What a deploy DOES with the registry's answer, at the two moments it matters:
# just before the image is pushed, and just after.
class ImageVisibilityGateTest < ActiveSupport::TestCase
  # Stands in for RegistryVisibility: answers in order, with its real Result.
  class Prober
    attr_reader :asked

    def initialize(*statuses) = (@statuses, @asked = statuses, 0)

    def check
      status = @statuses[[ @asked, @statuses.size - 1 ].min]
      @asked += 1
      RegistryVisibility::Result.new(status: status, registry: "docker.io",
                                     repository: "anorg/gated", detail: "the registry said #{status}")
    end
  end

  setup do
    user = User.create!(email: "ivg@example.com")
    @org = Organization.create_for(user, name: "IVG")
    server = @org.servers.create!(name: "box", status: "online", ip_address: "203.0.113.31")
    @app = @org.apps.create!(name: "Gated", slug: "gated", server: server, deploy_method: "kamal")
  end

  def gate(*statuses) = ImageVisibilityGate.new(@app, prober: Prober.new(*statuses))
  def declare_public(value = "true") = @app.env_variables.create!(key: "IMAGE_MAY_BE_PUBLIC", value: value)

  # ── before the push ───────────────────────────────────────────────────────

  test "a public repository stops the deploy before anything is pushed" do
    decision = gate(:public).before_push

    assert decision.blocked?
    assert_match(/anorg\/gated on docker.io is PUBLIC/, decision.message)
    assert_match(/Nothing was built or pushed/, decision.message)
  end

  # The remedy is an instruction someone follows blind, so it must be complete:
  # Force will not get past this, and it says what will.
  test "the refusal names the way through that does not skip every other gate" do
    message = gate(:public).before_push.message

    assert_match(/IMAGE_MAY_BE_PUBLIC=true/, message)
    assert_match(/Force does not override/, message)
  end

  test "a deliberately public image goes ahead, and never goes quiet" do
    declare_public

    decision = gate(:public).before_push

    assert decision.allowed?
    assert_equal :warn, decision.level
    assert_match(/IMAGE_MAY_BE_PUBLIC/, decision.message)
  end

  test "only an explicit affirmative declares a public image deliberate" do
    declare_public("false")
    assert gate(:public).before_push.blocked?

    @app.env_variables.find_by!(key: "IMAGE_MAY_BE_PUBLIC").update!(value: "  YES ")
    @app.reload
    assert gate(:public).before_push.allowed?
  end

  # Once the registry has said "public", only an acknowledgement that was
  # actually READ lets the deploy on. One that cannot be read is not one.
  test "an acknowledgement that cannot be read leaves a public verdict a refusal" do
    declare_public

    @app.stub(:env_hash, -> { raise ActiveRecord::ConnectionNotEstablished }) do
      assert gate(:public).before_push.blocked?
    end
  end

  test "a private repository goes ahead clean" do
    decision = gate(:private).before_push

    assert decision.allowed?
    assert_equal :ok, decision.level
  end

  test "an unpublished repository goes ahead with a warning that it will be checked again" do
    decision = gate(:unpublished).before_push

    assert decision.allowed?
    assert_equal :warn, decision.level
    assert_match(/again once the push has landed/, decision.message)
  end

  # The only alternative to warning is blocking, and a registry that is merely
  # slow would then stop every deploy on the fleet.
  test "an unknown answer warns and never blocks" do
    decision = gate(:unknown).before_push

    assert decision.allowed?
    assert_equal :warn, decision.level
  end

  # ── after the push ────────────────────────────────────────────────────────

  test "a repository this deploy created private is confirmed after the push" do
    subject = gate(:unpublished, :private)

    decision = subject.after_push(subject.before_push)

    assert decision.allowed?
    assert_equal :ok, decision.level
  end

  # The case the anonymous question alone cannot see coming: nothing to read
  # before the push, and a public repository after it.
  test "a repository this deploy created public is reported, loudly, as published" do
    subject = gate(:unpublished, :public)

    decision = subject.after_push(subject.before_push)

    assert decision.blocked?
    assert_match(/THIS DEPLOY PUBLISHED/, decision.message)
    assert_match(/anorg\/gated/, decision.message)
  end

  test "a deliberately public repository created by this deploy is a warning, not a refusal" do
    declare_public
    subject = gate(:unpublished, :public)

    decision = subject.after_push(subject.before_push)

    assert decision.allowed?
    assert_equal :warn, decision.level
  end

  # "Could not be asked before" does not support "this deploy published it".
  test "an answer that was unknown before the push is asked again, and claims only what it knows" do
    subject = gate(:unknown, :public)

    decision = subject.after_push(subject.before_push)

    assert decision.blocked?
    assert_no_match(/THIS DEPLOY PUBLISHED/, decision.message)
    assert_match(/may have been public all along/, decision.message)
  end

  test "a verdict that was already conclusive is not asked twice" do
    prober = Prober.new(:private)
    subject = ImageVisibilityGate.new(@app, prober: prober)

    assert_nil subject.after_push(subject.before_push)
    assert_equal 1, prober.asked
  end

  test "an answer still unknown after the push says nothing new" do
    subject = gate(:unknown, :unknown)

    assert_nil subject.after_push(subject.before_push)
  end

  # ── the record ────────────────────────────────────────────────────────────

  # A warning only a log holds is a warning nobody reads. The latest verdict is
  # kept on the app, so the app page can show it without asking the registry.
  test "each verdict is recorded on the app, with what it was about and when" do
    freeze_time do
      gate(:private).before_push

      recorded = @app.reload.image_visibility
      assert_equal "private", recorded["status"]
      assert_equal "anorg/gated", recorded["repository"]
      assert_equal "docker.io", recorded["registry"]
      assert_equal Time.current.iso8601, recorded["checked_at"]
    end
  end

  # The record is for the app page. A database that cannot take the write must
  # not be able to turn a private verdict into a failed deploy.
  test "a verdict that cannot be recorded is still the verdict" do
    @app.stub(:record_image_visibility!, ->(_result) { raise ActiveRecord::StatementInvalid, "no" }) do
      decision = gate(:private).before_push

      assert decision.allowed?
      assert_equal :ok, decision.level
    end
  end

  test "the record follows the push — the later verdict replaces the earlier one" do
    subject = gate(:unpublished, :public)

    subject.after_push(subject.before_push)

    assert_equal "public", @app.reload.image_visibility["status"]
  end
end
