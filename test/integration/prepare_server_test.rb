require "test_helper"

# "Prepare this server" as a person or an agent meets it, and what a new account is
# told when something is not open to it yet.
class PrepareServerFlowTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @owner, @org = signed_up_tenant
    @server = server!(@org)
  end

  def server!(org, **attrs)
    org.servers.create!({ name: "web-1", ip_address: "8.8.8.8", status: "online", ssh_user: "root", ownership_verified_at: Time.current,
                          ssh_key: org.ssh_keys.create!(name: "k", private_key: valid_private_key) }.merge(attrs))
  end

  def sign_in(user)
    ps = Passwordless::Session.create!(authenticatable: user)
    get "/users/sign_in/#{ps.identifier}/#{ps.token}"
  end

  def mcp(input, user: @owner, org: @org)
    raw, = ApiToken.generate(user: user, name: SecureRandom.hex(3), organization: org)
    post "/mcp/call", params: { name: "conductor_server", input: input }, headers: { "Authorization" => "Bearer #{raw}" }, as: :json
    response.body
  end

  # ---- who and when -----------------------------------------------------------

  test "a new account can prepare its own server, though it cannot run its own commands yet" do
    sign_in(@owner)
    get server_path(@server)
    assert_match "Prepare this server", response.body
    assert_match "Password logins and root logins will be turned off", response.body

    assert_enqueued_with(job: PrepareServerJob, args: [ @server.id ]) do
      post prepare_server_path(@server), params: { acknowledged: "1" }
    end
    assert @server.reload.prepare_running?
    refute OperatorPolicy.can?(@owner, @org, :execute)
  end

  test "nothing starts until the person agrees to the change of logins" do
    sign_in(@owner)
    assert_no_enqueued_jobs(only: PrepareServerJob) { post prepare_server_path(@server) }
    assert_redirected_to server_path(@server)
    assert_nil @server.reload.last_prepare_status
  end

  test "a second click does not start a second run, and a run that died can be repeated" do
    sign_in(@owner)
    assert @server.claim_prepare!
    assert_no_enqueued_jobs(only: PrepareServerJob) { post prepare_server_path(@server), params: { acknowledged: "1" } }

    @server.update_columns(last_prepare_at: 2.hours.ago)
    assert_enqueued_jobs(1, only: PrepareServerJob) { post prepare_server_path(@server), params: { acknowledged: "1" } }
  end

  test "an editor, another organization and an unproven server are refused" do
    editor = User.create!(email: "editor@example.com")
    @org.add_member(editor, role: :editor)
    sign_in(editor)
    assert_no_enqueued_jobs(only: PrepareServerJob) { post prepare_server_path(@server), params: { acknowledged: "1" } }

    stranger, = signed_up_tenant(email: "other@example.com")
    sign_in(stranger)
    assert_no_enqueued_jobs(only: PrepareServerJob) { post prepare_server_path(@server), params: { acknowledged: "1" } }

    @server.update_columns(ownership_verified_at: nil)
    sign_in(@owner)
    assert_no_enqueued_jobs(only: PrepareServerJob) { post prepare_server_path(@server), params: { acknowledged: "1" } }
    get server_path(@server)
    refute_match prepare_server_path(@server), response.body
  end

  test "a server that already has a web edge is not offered it" do
    sign_in(@owner)
    @server.update!(edge_type: "caddy", edge_checked_at: Time.current)
    get server_path(@server)
    refute_match prepare_server_path(@server), response.body
  end

  test "an agent sees what it does first, and starts it with confirm" do
    assert_no_enqueued_jobs(only: PrepareServerJob) do
      body = mcp({ action: "prepare", server_id: @server.id })
      assert_match "Password logins and root logins will be turned off", body
      assert_match "confirm", body
    end
    assert_enqueued_jobs(1, only: PrepareServerJob) { mcp({ action: "prepare", server_id: @server.id, confirm: true }) }
    assert_match "already", mcp({ action: "prepare", server_id: @server.id, confirm: true })
  end

  # ---- the job ----------------------------------------------------------------

  test "the job records each step, and the page shows where it stopped" do
    failing = Object.new
    failing.define_singleton_method(:call) do
      PrepareServer::Result.new(ok: false, steps: [ { step: "check", ok: true }, { step: "docker", ok: false } ], error: "docker: no space left")
    end
    PrepareServer.stub(:new, ->(*, **) { failing }) { PrepareServerJob.perform_now(@server.id) }

    @server.reload
    assert_equal "failed", @server.last_prepare_status
    sign_in(@owner)
    get server_path(@server)
    assert_match "no space left", response.body
    assert_match "Install Docker", response.body
    assert_match prepare_server_path(@server), response.body, "it can be run again"
  end

  test "a job that raises does not leave the server 'running' for ever" do
    boom = Object.new
    boom.define_singleton_method(:call) { raise "lost the connection" }
    @server.claim_prepare!
    PrepareServer.stub(:new, ->(*, **) { boom }) { assert_nothing_raised { PrepareServerJob.perform_now(@server.id) } }
    assert_equal "failed", @server.reload.last_prepare_status
    assert_match "lost the connection", @server.prepare_error
  end

  # ---- guided setup -----------------------------------------------------------

  test "guided setup starts from root, gives a command to paste, and goes on to prepare" do
    @server.destroy!
    sign_in(@owner)
    get onboarding_server_path
    assert_select "input[name='server[ssh_user]'][value=root]"

    post onboarding_server_path, params: { server: { name: "web-2", ip_address: "8.8.4.4", ssh_user: "root" } }
    server = @org.servers.find_by!(name: "web-2")
    follow_redirect!
    assert_select "#install-key-command", text: /conductor-verify-#{server.reload.ownership_nonce}/

    SshConnection.stub(:new, FakeOwnershipSsh.new("conductor-verify-#{server.ownership_nonce}\n")) do
      post verify_onboarding_server_path(server)
    end
    assert_redirected_to onboarding_server_verification_path(server)
    follow_redirect!
    assert_match "Prepare this server", response.body
    assert_match onboarding_agent_path, response.body
  end

  test "the command adds the line once more without touching what is there" do
    line = "ssh-ed25519 AAAAC3 conductor-verify-abc"
    in_a_sandbox(files: { ".ssh/authorized_keys" => "ssh-rsa EXISTING nonewline" }) do |dir|
      _, err, status = run_shell(ServerOwnership.install_command(line), env: { "HOME" => dir })
      assert_equal 0, status, err
      assert_equal [ "ssh-rsa EXISTING nonewline", line ], File.read("#{dir}/.ssh/authorized_keys").lines.map(&:strip).reject(&:empty?)
      assert_equal "600", File.stat("#{dir}/.ssh/authorized_keys").mode.to_s(8).last(3)
    end
    in_a_sandbox do |dir|
      assert_equal 0, run_shell(ServerOwnership.install_command(line), env: { "HOME" => dir }).last
      assert_equal line, File.read("#{dir}/.ssh/authorized_keys").strip
      assert_equal "700", File.stat("#{dir}/.ssh").mode.to_s(8).last(3)
    end
  end

  # ---- honest messages --------------------------------------------------------

  test "a new account's owner is told it is new, not that they are not an owner" do
    @org.update!(card_verified_at: Time.zone.local(2026, 12, 1, 9))
    said = /new account.*8 December 2026/

    sign_in(@owner)
    get scripts_path
    assert_match said, flash[:alert]
    refute_match(/requires? an organization owner/, flash[:alert])

    script = @org.scripts.create!(name: "probe", body: "echo hi", script_type: "provision")
    assert_match said, mcp({ action: "run_script", server_id: @server.id, script_name: "probe" })

    raw, = ApiToken.generate(user: @owner, name: "t", organization: @org)
    post "/api/v1/scripts/run", params: { script_id: script.id, server_id: @server.id }, headers: { "Authorization" => "Bearer #{raw}" }
    assert_response :forbidden
    assert_match said, response.body
  end

  # A flag stops the automatic promotion, so a date would be a promise nobody keeps.
  test "a flagged new account is not promised a date" do
    @org.flag_abuse!(:ssh_attempts)
    refusal = OperatorPolicy.trust_refusal(@owner, @org, :execute)
    assert_match(/new account/, refusal)
    refute_match(/\d{4}/, refusal)
    assert_match(/reviewed/, refusal)
  end

  test "an editor of a trusted organization still hears that an owner is needed" do
    @org.change_trust!("trusted", reason: "test")
    editor = User.create!(email: "editor@example.com")
    @org.add_member(editor, role: :editor)
    assert_nil OperatorPolicy.trust_refusal(editor, @org, :execute)
    sign_in(editor)
    get scripts_path
    assert_match(/organization owner/, flash[:alert])
  end

  test "the deploy gate points an at-risk server at Prepare" do
    app = @org.apps.create!(name: "a", slug: "a-app", server: @server, deploy_method: "docker", repository_url: "https://github.com/x/y.git")
    @server.record_audit!(:at_risk)
    row = DeployPreflight.new(app.reload).check.checks.find { |c| c.key == :audit }
    assert_equal :fail, row.status
    assert_match(/Prepare this server/, row.detail)
  end
end
