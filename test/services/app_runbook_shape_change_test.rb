require "test_helper"

# An app's runbook is materialized the first time anyone ticks or edits it, and
# the row remembers the recipe it was copied from. Before this, an app that
# changed shape (docker -> kamal) kept serving its OLD shape's runbook forever:
# a kamal app was told "there is no kamal release history, so there is no
# rollback" while kamal rollback was right there.
class AppRunbookShapeChangeTest < ActiveSupport::TestCase
  setup do
    FleetRecipes.seed!
    user = User.create!(email: "rb@example.com")
    @org = Organization.create_for(user, name: "Acme")
    @server = @org.servers.create!(name: "fleet", status: "online", edge_type: "kamal_proxy")
    @app = @org.apps.create!(name: "Appone", slug: "appone", server: @server, deploy_method: "docker")
  end

  def materialize_as_docker!
    runbook = AppRunbook.new(@app)
    runbook.check_item(item_id: "network", done: true)
    assert_equal "plain-docker-app", Jazari::Runbook.find_by(runbookable: @app).recipe_id
  end

  test "a runbook materialized under the old shape is replaced by the new shape's recipe" do
    materialize_as_docker!
    @app.update_columns(deploy_method: "kamal")

    resolved = AppRunbook.new(@app.reload).resolve

    assert_equal FleetRecipes.canon["kamal-proxy-app"][:description], resolved.description
    refute_includes resolved.description, "no kamal release history"
    refute(resolved.checklist.any? { |i| i[:id] == "network" }, "docker-only step survived the shape change")
  end

  test "steps an operator added survive the shape change, unticked state included" do
    materialize_as_docker!
    AppRunbook.new(@app).add_item(content: "warm the cache after deploy")
    @app.update_columns(deploy_method: "kamal")

    resolved = AppRunbook.new(@app.reload).resolve

    assert(resolved.checklist.any? { |i| i[:text] == "warm the cache after deploy" })
    assert_equal "kamal-proxy-app", Jazari::Runbook.find_by(runbookable: @app).recipe_id
  end

  test "an operator's own prose is kept, under a heading that names the old shape" do
    materialize_as_docker!
    AppRunbook.new(@app).set_runbook(description: "Ping the on-call channel before deploying.")
    @app.update_columns(deploy_method: "kamal")

    description = AppRunbook.new(@app.reload).resolve.description

    assert description.start_with?(FleetRecipes.canon["kamal-proxy-app"][:description].to_s.strip)
    assert_includes description, "Ping the on-call channel before deploying."
    assert_includes description, "plain-docker-app"
  end

  test "a runbook that already matches the shape is left exactly as it is" do
    materialize_as_docker!
    before = Jazari::Runbook.find_by(runbookable: @app).lock_version

    AppRunbook.new(@app).resolve

    assert_equal before, Jazari::Runbook.find_by(runbookable: @app).lock_version
  end

  # Audit finding: an operator who reworded a stock step kept its id, so the
  # carry-over filter dropped the edit. The text survives in the notes.
  test "a stock step the operator reworded survives as a note, not silently" do
    materialize_as_docker!
    runbook = AppRunbook.new(@app)
    resolved = runbook.resolve
    edited = resolved.checklist.map { |i| i[:id] == "deploy" ? i.merge(text: "Deploy only after 18:00 UTC") : i }
    Jazari.customize(target: runbook.target, expected_revision: resolved.revision, topic: resolved.topic,
                     description: resolved.description, checklist: edited)
    @app.update_columns(deploy_method: "kamal")

    assert_includes AppRunbook.new(@app.reload).resolve.description, "Deploy only after 18:00 UTC"
  end

  test "if the rebuild cannot finish, the old runbook is left whole rather than half-reset" do
    materialize_as_docker!
    AppRunbook.new(@app).add_item(content: "warm the cache")
    @app.update_columns(deploy_method: "kamal")

    Jazari.stub(:customize, ->(**) { raise Jazari::RevisionConflict, "someone else wrote" }) do
      AppRunbook.new(@app.reload).resolve
    end

    record = Jazari::Runbook.find_by(runbookable: @app)
    assert record, "the reset was committed without the rebuild"
    assert(Array(record.checklist).any? { |i| (i["text"] || i[:text]) == "warm the cache" })
  end
end
