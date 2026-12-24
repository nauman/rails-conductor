require "test_helper"

# Server names are unique per organization, so an instance-wide actor can name two
# boxes at once. Acting on whichever row came back first would reboot, remove or
# cut over the wrong machine.
class AmbiguousServerNameTest < ActiveSupport::TestCase
  include ActorScoped

  setup do
    @user = User.create!(email: "ambiguous@example.com", admin: true)
    @first = Organization.create_for(@user, name: "First")
    @second = Organization.create_for(@user, name: "Second")
    @a = @first.servers.create!(name: "web-01", status: "online", ip_address: "10.0.0.21")
    @b = @second.servers.create!(name: "web-01", status: "online", ip_address: "10.0.0.22")
  end

  test "a name two visible servers share finds neither" do
    assert_nil find_server("server_name" => "web-01")
  end

  test "an id still names exactly one of them" do
    assert_equal @b, find_server("server_id" => @b.id)
  end

  test "a name only one visible server has still resolves" do
    only = @second.servers.create!(name: "web-02", status: "online", ip_address: "10.0.0.23")
    assert_equal only, find_server("server_name" => "web-02")
  end

  test "remove by a shared name deletes nothing" do
    res = ConductorServerTool.new(user: @user).call("action" => "remove", "server_name" => "web-01")
    refute res.success?
    assert Server.exists?(@a.id)
    assert Server.exists?(@b.id)
  end

  test "no tool looks a server up by name around the guard" do
    offenders = Dir[Rails.root.join("app/tools/**/*.rb")].select { |f| File.read(f).include?("visible_servers.find_by(name:") }
    assert_empty offenders
  end
end
