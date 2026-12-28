require "test_helper"

# An invited customer is not the operator's own team. "Invited" used to mean
# "trusted like us": Conductor would run the customer's repo on its own host, dial
# any address they typed, and hand a full operator org to anyone they invited.
# These prove a customer org is trusted with its own servers and nothing of ours.
class CustomerOrganizationTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include ActionMailer::TestHelper

  class RecordingShell
    attr_reader :runs
    def initialize = @runs = []

    def run(*command, chdir: nil, env: {})
      @runs << command
      LocalShell::Result.new(success: false, exit_code: 1, output: "recorded")
    end
  end

  setup do
    @admin = User.create!(email: "ops@example.com", admin: true)
    @admin.ensure_personal_organization!
    @owner = User.create!(email: "owner@customer.example")
    @org = Organization.create!(name: "Customer", signup_source: "customer", onboarded_at: Time.current)
    @org.add_member(@owner, role: :owner)
  end

  def sign_in(user)
    ps = Passwordless::Session.create!(authenticatable: user)
    get "/users/sign_in/#{ps.identifier}/#{ps.token}"
  end

  def server!(org = @org, attrs = {})
    key = org.ssh_keys.create!(name: "k#{SecureRandom.hex(2)}", private_key: valid_private_key)
    org.servers.create!({ name: "web-1", ip_address: "8.8.8.8", status: "online", ssh_key: key }.merge(attrs))
  end

  def app!(org = @org, attrs = {})
    org.apps.new({ name: "a", slug: "customer-a", server: attrs[:server] || server!(org), deploy_method: "docker",
                   repository_url: "https://github.com/x/y.git" }.merge(attrs)).tap { |a| a.save!(validate: false) }
  end

  # ---- nothing on Conductor's host --------------------------------------------

  test "a customer's repo never reaches a shell on Conductor's host" do
    app = app!(@org, deploy_method: "kamal", build_venue: "target")
    shell = RecordingShell.new

    refute KamalDeployer.new(app, app.deployments.create!(status: "pending"), shell: shell).deploy!

    assert_empty shell.runs
  end

  test "a customer cannot choose a control build and defaults to its own server" do
    app = @org.apps.create!(name: "a", slug: "customer-a", server: server!, deploy_method: "docker",
                            repository_url: "https://github.com/x/y.git")
    assert_equal "target", app.build_venue
    app.build_venue = "control"
    refute app.valid?
    assert_match(/customer organizations never run/, app.errors[:build_venue].join)
    refute OperatorPolicy.can?(@owner, @org, :control_build)
  end

  # The grant reaches the operator's own repositories.
  test "a customer never gets the operator's GitHub App, even holding a grant" do
    @org.update!(github_app_granted_at: Time.current)
    refute GithubApp.serves?(@org)
  end

  # ---- guards stay on ---------------------------------------------------------

  test "a customer server must be on a public address and prove control before any connection" do
    refute @org.servers.new(name: "lan", ip_address: "10.0.0.5", status: "offline").valid?

    server = server!
    refute server.ownership_verified?
    dialled = false
    Net::SSH.stub(:start, ->(*) { dialled = true }) { SshConnection.new(server).execute("true") }
    refute dialled
  end

  test "one customer cannot reserve an address against another, nor point at the operator's servers" do
    server!(@org, ip_address: "8.8.4.4")
    server!(Organization.create_for(@admin, name: "ops"), ip_address: "9.9.9.9")
    other = Organization.create!(name: "Other", signup_source: "customer")

    assert other.servers.new(name: "shared", ip_address: "8.8.4.4", status: "offline").valid?
    refute other.servers.new(name: "ours", ip_address: "9.9.9.9", status: "offline").valid?
  end

  # ---- full control of its own servers ----------------------------------------

  test "a customer owner has every owner power over its own servers, without new-account limits" do
    %i[deploy configure read destroy execute credentials manage_members repository].each do |capability|
      assert OperatorPolicy.can?(@owner, @org, capability), capability
    end
    3.times { |i| server!(@org, name: "s#{i}", ip_address: "8.8.4.#{i + 1}") }
    assert_nil TenantLimits.limits_for(@org)
    assert_nil @org.tenant_access_refusal, "a customer is invoiced by hand, there is no card check"
  end

  # ---- no way out into an operator org ----------------------------------------

  test "an org created by a customer's people is a customer org too" do
    extra = Organization.create_for(@owner, name: "second")

    assert extra.customer?
    refute extra.control_plane_execution_allowed?
  end

  test "someone a customer invited and then removed does not land in an operator org" do
    @org.invitations.create!(email: "friend@customer.example", role: "member", invited_by: @owner)
    friend = User.accept_pending_invitation("friend@customer.example")
    friend.memberships.destroy_all

    refute friend.reload.ensure_personal_organization!.control_plane_execution_allowed?
  end

  test "nobody lands in an operator org because nothing is left that tells where they came from" do
    nobody = User.create!(email: "nobody@customer.example")
    converted = Organization.create!(name: "Converted")
    converted.add_member(User.create!(email: "boss@customer.example"), role: :owner)
    converted.add_member(nobody)
    converted.treat_as_customer!(by: @admin)
    nobody.memberships.sole.destroy!

    assert nobody.reload.ensure_personal_organization!.customer?
    refute Organization.create_for(nobody, name: "again").control_plane_execution_allowed?
  end

  test "a new organization asked for while the only one is being deleted is still an outsider's" do
    person = User.create!(email: "quick@example.com")
    theirs = Organization.create_for(person, name: "Theirs")
    theirs.update!(signup_source: "customer", onboarded_at: Time.current)
    sign_in(person)
    create = Organization.method(:create_for)
    gone_first = ->(user, **options) { Membership.where(user_id: user.id).delete_all; create.call(user, **options) }
    Organization.stub(:create_for, gone_first) { post organizations_path, params: { organization: { name: "Second" } } }
    assert_equal "customer", Organization.find_by!(name: "Second").signup_source
  end

  test "someone whose only organization is suspended gets no trusted one beside it" do
    ours = Organization.create!(name: "Was ours")
    ours.add_member(mate = User.create!(email: "mate@example.com"), role: :owner)
    ours.suspend!(by: @admin)
    refute Organization.create_for(mate, name: "side").control_plane_execution_allowed?
  end

  test "somebody an admin adds by hand is one of ours" do
    @admin.organizations.sole.update!(onboarded_at: Time.current)
    sign_in(@admin)
    post users_path, params: { email: "mate@example.com" }
    assert User.find_by!(email: "mate@example.com").organizations.sole.control_plane_execution_allowed?
  end

  test "an account added by mistake can be removed again, and one in use cannot" do
    @admin.organizations.sole.update!(onboarded_at: Time.current)
    sign_in(@admin)
    post users_path, params: { email: "typo@example.com" }
    typo = User.find_by!(email: "typo@example.com")
    assert_difference([ "User.count", "Organization.count" ], -1) { delete user_path(typo) }

    post users_path, params: { email: "mate@example.com" }
    mate = User.find_by!(email: "mate@example.com")
    server!(mate.organizations.sole)
    assert_no_difference([ "User.count", "Organization.count" ]) { delete user_path(mate) }
    assert_match(/last owner/, flash[:alert])
  end

  test "an account does not take along what an admin noted about its organization, or one being set up" do
    @admin.organizations.sole.update!(onboarded_at: Time.current)
    sign_in(@admin)
    stopped, flagged, starting = %w[stopped flagged starting].map do |name|
      post users_path, params: { email: "#{name}@example.com" }
      User.find_by!(email: "#{name}@example.com")
    end
    stopped.organizations.sole.suspend!(by: @admin, reason: "admin")
    flagged.organizations.sole.flag_abuse!(:api_throttle, "over the limit")
    [ stopped, flagged ].each do |user|
      assert_no_difference([ "User.count", "Organization.count", "TrustEvent.count", "AbuseFlag.count" ]) { delete user_path(user) }
      assert_match(/last owner/, flash[:alert])
    end

    # Its owner finishes the setup after the list of organizations was read.
    theirs = starting.organizations.sole
    finish = lambda do |*, payload|
      next if theirs.nil? || !payload[:sql].match?(/FROM "memberships".*"role"/)
      done, theirs = theirs, nil
      Organization.where(id: done.id).update_all(onboarded_at: Time.current)
    end
    ActiveSupport::Notifications.subscribed(finish, "sql.active_record") do
      assert_no_difference([ "User.count", "Organization.count" ]) { delete user_path(starting) }
    end
    assert_nil theirs, "the setup was finished during the removal"
  end

  test "an organization that uses the operator's things cannot become a customer until it has its own" do
    team = Organization.create!(name: "Team")
    theirs = SshKey.create!(name: "laptop", private_key: valid_private_key)
    server = server!(team, ssh_key: theirs)
    ours = Server.create!(name: "ops-box", ip_address: "10.0.0.9", status: "online")
    app!(team, server: ours)
    key = Credential.create!(name: "r2", provider: "cloudflare", api_key: "AK", api_secret: "SK", account_id: "acct1")
    backup = team.backups.create!(provider: "cloudflare_r2", bucket_name: "bucket", credential: key, server: server)

    error = assert_raises(Organization::SourceChangeRefused) { team.treat_as_customer!(by: @admin) }
    [ "server web-1 (SSH key laptop)", "app a (server)", "backup #{backup.id} (credential)" ].each { |name| assert_includes error.message, name }
    assert_nil team.reload.signup_source

    server.update!(ssh_key: team.ssh_keys.create!(name: "own", private_key: valid_private_key))
    team.apps.each(&:destroy!)
    backup.destroy!
    team.treat_as_customer!(by: @admin)
    assert team.customer?
    assert server.reload.valid?
  end

  test "an admin's open invitation does not survive the change" do
    team = Organization.create!(name: "Team")
    team.invitations.create!(email: @admin.email, invited_by: @owner)
    kept = team.invitations.create!(email: "colleague@customer.example", invited_by: @owner)
    team.treat_as_customer!(by: @admin)
    assert_equal [ kept ], team.invitations.reload.to_a
  end

  test "a sign-up from the open era does not mint an operator org once sign-up closes" do
    user, = signed_up_tenant

    extra = Organization.create_for(user, name: "second")

    assert_equal "new", extra.trust_level
    assert extra.card_check_required?
  end

  test "the operator's own people still get an operator org, even if a customer invites them" do
    mate = User.create!(email: "mate@example.com")
    Organization.create_for(@admin, name: "ops").add_member(mate, role: :editor)
    @org.add_member(mate, role: :member)

    assert Organization.create_for(mate, name: "side").control_plane_execution_allowed?
  end

  # ---- the setting ------------------------------------------------------------

  test "an admin creates a customer org, stays out of it, and its owner is invited into guided setup" do
    sign_in(@admin)
    assert_enqueued_emails(1) do
      post admin_organizations_path, params: { organization: { name: "Newco", owner_email: " Boss@Newco.example " } }
    end

    org = Organization.find_by!(name: "Newco")
    assert org.customer?
    assert_empty org.users
    invitation = org.invitations.pending.sole
    assert_equal [ "boss@newco.example", "owner" ], [ invitation.email, invitation.role ]

    reset!
    get accept_invitation_path(token: invitation.token)
    follow_redirect!
    follow_redirect! unless response.location == onboarding_url
    assert_redirected_to onboarding_path
    patch onboarding_path, params: { organization: { name: "Newco" } }
    assert_redirected_to onboarding_server_path
  end

  test "a customer org without a usable owner address is not created" do
    sign_in(@admin)
    [ "", "not-an-address", @admin.email ].each do |email|
      assert_no_difference("Organization.count") do
        post admin_organizations_path, params: { organization: { name: "Newco", owner_email: email } }
      end
      assert_response :unprocessable_entity
    end
  end

  test "the owner's invitation can be sent again" do
    sign_in(@admin)
    @org.invitations.create!(email: "boss@customer.example", role: "owner", invited_by: @admin)
    assert_enqueued_emails(1) { post resend_invitations_admin_organization_path(@org) }
  end

  test "an existing invited org becomes a customer: guards on, and undoing it restores everything" do
    invited = Organization.create_for(User.create!(email: "invited@example.com"), name: "Invited")
    app = app!(invited)
    server = app.server
    inherited = app!(invited, slug: "customer-b", server: app.server)
    app.update_columns(build_venue: "control")
    assert invited.control_plane_execution_allowed?
    sign_in(@admin)

    post customer_admin_organization_path(invited)
    invited.reload
    assert invited.customer?
    refute invited.control_plane_execution_allowed?
    refute Server.find(server.id).ownership_verified?, "its servers must prove control before the next connection"
    assert App.find(app.id).update(status: "running"), "marking an org must not leave its apps unsaveable"
    refute App.find(app.id).tap { |a| a.build_venue = nil }.valid?
    shell = RecordingShell.new
    refute KamalDeployer.new(App.find(app.id), app.deployments.create!(status: "pending"), shell: shell).deploy!
    assert_empty shell.runs, "a control venue chosen earlier is not a way in"
    assert_equal @admin, invited.trust_events.last.user

    post team_admin_organization_path(invited)
    assert invited.reload.control_plane_execution_allowed?
    assert Server.find(server.id).ownership_verified?
    assert_equal "control", app.reload.build_venue
    assert_nil inherited.reload.build_venue
  end

  # A deploy job can already hold the app, with its org loaded, when an admin marks
  # the org. The refusal asks the database, not the copy in memory.
  test "a deploy already holding the app sees the org it belongs to now" do
    invited = Organization.create_for(User.create!(email: "invited@example.com"), name: "Invited")
    app = app!(invited, deploy_method: "kamal", self_describing: true)
    held = App.find(app.id)
    assert held.organization.control_plane_execution_allowed?
    Organization.find(invited.id).treat_as_customer!(by: @admin)
    shell = RecordingShell.new

    refute KamalDeployer.new(held, app.deployments.create!(status: "pending"), shell: shell).deploy!
    ops_app = App.find(app.id)
    ops_app.association(:organization).target = invited # still the operator's, in memory
    assert_match(/customer organizations never run/, KamalOps.new(ops_app).unavailable_reason)
    assert_empty shell.runs
  end

  test "an app moved to a customer org while a deploy held it is refused" do
    invited = Organization.create_for(User.create!(email: "invited@example.com"), name: "Invited")
    app = app!(invited, deploy_method: "kamal", self_describing: true)
    held = App.find(app.id).tap(&:organization)
    App.where(id: app.id).update_all(organization_id: @org.id)

    assert_match(/customer organizations never run/, held.current_control_plane_refusal)
    assert_equal invited, held.organization, "asking changes nothing on the app in hand"
  end

  # The check runs when a deploy starts; the deploy can then run for a long time.
  test "an org cannot be marked while one of its deploys is running" do
    invited = Organization.create_for(User.create!(email: "invited@example.com"), name: "Invited")
    deployment = app!(invited).deployments.create!(status: "building")

    error = assert_raises(Organization::SourceChangeRefused) { invited.treat_as_customer!(by: @admin) }
    assert_match(/deploy/, error.message)
    assert_nil invited.reload.signup_source

    deployment.update!(status: "succeeded")
    invited.treat_as_customer!(by: @admin)
    assert invited.reload.customer?
  end

  # Only a customer org's apps are let off re-checking a venue they already had.
  test "a suspended operator org's control app is refused on every save, as before" do
    org = Organization.create_for(User.create!(email: "team@example.com"), name: "Team")
    app = app!(org)
    app.update_columns(build_venue: "control")
    org.update_columns(trust_level: "suspended")

    refute App.find(app.id).update(status: "running")
  end

  test "the operator's own org and a self-signed-up org cannot be marked" do
    own = Organization.create_for(@admin, name: "ops")
    _user, signed_up = signed_up_tenant
    sign_in(@admin)

    [ own, signed_up ].each do |org|
      before = org.signup_source
      post customer_admin_organization_path(org)
      if before.nil?
        assert_nil org.reload.signup_source
      else
        assert_equal before, org.reload.signup_source
      end
    end
    post team_admin_organization_path(signed_up)
    assert signed_up.reload.self_signed_up?, "a stranger's org is never promoted to the operator's team"
  end

  test "only a platform admin can use the setting" do
    invited = Organization.create_for(User.create!(email: "invited@example.com"), name: "Invited")
    sign_in(@owner)

    post team_admin_organization_path(@org)
    assert @org.reload.customer?
    post customer_admin_organization_path(invited)
    assert_nil invited.reload.signup_source
    assert_no_difference("Organization.count") do
      post admin_organizations_path, params: { organization: { name: "X", owner_email: "x@example.com" } }
    end
  end

  test "the admin pages show who is a customer" do
    sign_in(@admin)
    get admin_organizations_path
    assert_select "td", text: /Customer org/
    get admin_organization_path(@org)
    assert_match(/customer/i, response.body)
    get new_admin_organization_path
    assert_response :success
  end

  test "an unproven server's page leads to the verification step" do
    server = server!
    sign_in(@owner)
    get server_path(server)
    assert_select "a[href=?]", onboarding_server_verification_path(server)
  end

  # ---- existing orgs ----------------------------------------------------------

  test "every org that exists today is unchanged" do
    user = User.create!(email: "invited@example.com")
    org = Organization.create_for(user, name: "Invited")

    assert_nil org.signup_source
    assert org.control_plane_execution_allowed?
    refute org.untrusted_network_origin?
    assert org.servers.new(name: "lan", ip_address: "10.0.0.5", status: "offline").valid?
    assert Organization.create_for(user, name: "second").control_plane_execution_allowed?
  end
end
