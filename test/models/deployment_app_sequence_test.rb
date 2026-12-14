require "test_helper"

# Deployment ids are fleet-wide, so one app's history skips every id another app
# took in between — and a skipped id reads as a missing deploy. The per-app
# sequence is the number an operator of ONE app can count on.
class DeploymentAppSequenceTest < ActiveSupport::TestCase
  setup do
    user = User.create!(email: "seq@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @one = @org.apps.create!(name: "Appone", slug: "appone", deploy_method: "kamal")
    @two = @org.apps.create!(name: "Apptwo", slug: "apptwo", deploy_method: "kamal")
  end

  test "each app counts its own deploys from 1, whatever the fleet-wide id" do
    a1 = @one.deployments.create!(status: "succeeded")
    b1 = @two.deployments.create!(status: "succeeded")
    a2 = @one.deployments.create!(status: "succeeded")

    assert_equal [ 1, 1, 2 ], [ a1, b1, a2 ].map(&:app_sequence)
    assert_operator a2.id - a1.id, :>, 1, "the fleet-wide id skipped the other app's deploy"
  end

  test "blocked and failed attempts are numbered too, so the app's own list has no gaps" do
    @one.deployments.create!(status: "blocked")
    @one.deployments.create!(status: "failed")
    third = @one.deployments.create!

    assert_equal 3, third.app_sequence
  end

  test "an existing sequence is never renumbered by a later save" do
    first = @one.deployments.create!
    first.update!(status: "succeeded")

    assert_equal 1, first.reload.app_sequence
  end

  test "the label names the app, the per-app number and the fleet-wide id" do
    d = @one.deployments.create!
    d.reload

    assert_equal "Appone deploy ##{d.app_sequence}", d.app_label
    assert_match(/fleet-wide/, Deployment::ID_SCOPE_NOTE)
    assert_equal({ deployment_id: d.id, app_deploy_number: 1, deploy_label: "Appone deploy #1",
                   deployment_id_scope: Deployment::ID_SCOPE_NOTE }, d.numbering)
  end

  test "the numbering continues after the highest existing number, not the count" do
    @one.deployments.create!(status: "succeeded").update_columns(app_sequence: 57)

    assert_equal 58, @one.deployments.create!.app_sequence
  end
end
