require "test_helper"

class BackupConfigToolTest < ActiveSupport::TestCase
  setup do
    @user = User.create!(email: "cfg@example.com")
    @org = Organization.create_for(@user, name: "Acme")
    @server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.6")
    @app = @org.apps.create!(name: "Pad", slug: "pad", server: @server, deploy_method: "kamal",
                             repository_url: "https://github.com/x/pad.git")
    @token = @org.credentials.create!(name: "cf api token", provider: "cloudflare", api_key: "TOKEN-zz1")
    @keys = @org.credentials.create!(name: "r2 keys", provider: "cloudflare", api_key: "AK-zz2", api_secret: "SK-zz3",
                                     account_id: "acct9", verified_at: Time.current)
    @backup = @org.backups.create!(app: @app, server: @server, provider: "cloudflare_r2", bucket_name: "bk-backups",
                                   status: "failed", credential: @token, enabled: true)
  end

  def call(**input)
    ConductorDatabaseTool.new(user: @user).call({ "action" => "backup_config", "app_name" => "Pad" }.merge(input.stringify_keys))
  end

  test "a bare call reports the backup and the storage credentials, changing nothing" do
    result = call
    assert result.success?, result.error

    row = result.value[:backups].first
    assert_equal true, row[:enabled]
    assert_equal({ id: @token.id, name: "cf api token", provider: "cloudflare", has_access_key: true, has_secret: false, has_account_id: false }, row[:credential])
    assert_equal [ @keys.id ], result.value[:storage_credentials].map { |c| c[:id] }
    assert_empty result.value[:changed]
    assert_equal @token, @backup.reload.credential
  end

  test "no secret or key value is ever in the reply" do
    json = call(credential_id: @keys.id).value.except(:_organization).to_json
    %w[TOKEN-zz1 AK-zz2 SK-zz3].each { |v| refute_includes json, v }
  end

  test "enabled=false pauses the schedule and true resumes it" do
    assert call(enabled: false).success?
    refute @backup.reload.enabled
    assert_nil @backup.next_run_at

    assert call(enabled: true).success?
    assert @backup.reload.enabled
  end

  test "enabled=true on an enabled backup keeps a due run due" do
    due = 1.hour.ago.change(usec: 0)
    @backup.update_column(:next_run_at, due)

    assert call(enabled: true).success?
    assert_equal due, @backup.reload.next_run_at
  end

  test "credential_id repoints the backup to a storage credential with S3 keys" do
    assert call(credential_id: @keys.id).success?
    assert_equal @keys, @backup.reload.credential
  end

  test "a storage connection brings its own service and bucket, once it has passed its test" do
    storage = @org.credentials.create!(name: "wasabi", provider: "object_storage", storage_vendor: "wasabi", region: "us-east-1",
                                       bucket_name: "acme-backups", api_key: "WK-zz4", api_secret: "WS-zz5")
    assert_match(/has not passed its test/, call(credential_id: storage.id).error)

    storage.update!(verified_at: Time.current)
    assert call(credential_id: storage.id).success?
    assert_equal [ "wasabi", "acme-backups" ], @backup.reload.then { |b| [ b.provider, b.bucket_name ] }
  end

  test "a credential without a secret is refused" do
    result = call(credential_id: @token.id)
    refute result.success?
    assert_match(/no S3 access key and secret/, result.error)
  end

  test "a credential that cannot reach the backup's destination is refused" do
    aws = @org.credentials.create!(name: "aws keys", provider: "aws", api_key: "A", api_secret: "S", region: "eu-west-1")
    no_account = @org.credentials.create!(name: "r2 no account", provider: "cloudflare", api_key: "A", api_secret: "S")

    assert_match(/cannot upload to backup/, call(credential_id: aws.id).error)
    assert_match(/cannot upload to backup/, call(credential_id: no_account.id).error)
    assert_equal @token, @backup.reload.credential
  end

  # R2 keys are S3 keys; the fleet stores them as `aws` credentials with an
  # account id. The kind must not refuse them.
  test "R2 keys stored as an aws credential with an account id can be pointed at R2" do
    r2_as_aws = @org.credentials.create!(name: "R2 object storage", provider: "aws", api_key: "A", api_secret: "S",
                                         account_id: "acct7")

    assert call(credential_id: r2_as_aws.id).success?
    assert_equal r2_as_aws, @backup.reload.credential
  end

  test "another organization's credential is refused" do
    other = Organization.create_for(User.create!(email: "x@example.com"), name: "Other")
    foreign = other.credentials.create!(name: "theirs", provider: "cloudflare", api_key: "A", api_secret: "S")

    refute call(credential_id: foreign.id).success?
    assert_equal @token, @backup.reload.credential
  end

  test "changes are owner-only; a bare read is operator work" do
    assert_nil ToolAuthorization.capability_for("conductor_database", "backup_config", { "app_name" => "Pad" })
    assert_equal :credentials, ToolAuthorization.capability_for("conductor_database", "backup_config", { "enabled" => false })
    assert_equal :credentials, ToolAuthorization.capability_for("conductor_database", "backup_config", { "credential_id" => 1 })
  end
end
