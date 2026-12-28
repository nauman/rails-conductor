# See and change an app's database backup over MCP: whether it runs, and which
# storage credential it uploads with. Read-only unless `enabled` or
# `credential_id` is given.
#
# Two failures this exists for. A backup of an app that is stopped, or keeps no
# data, fails every night and emails about it; pausing it is the honest state.
# And a backup pointed at a credential with no S3 secret (a Cloudflare API token)
# dumps the database and then cannot upload; repointing it fixes that without
# anyone handling a key. Nothing here returns a secret: credentials are described
# by name and by whether a key and secret are present.
class BackupConfigTool
  include ActorScoped

  def initialize(user:)
    @user = user
  end

  def call(input)
    app = find_app(input)
    return Result.fail("App not found: #{input['app_id'] || input['app_name']}") unless app

    backups = app.backups.order(:id).to_a
    return Result.fail("#{app.name} has no backup configured") if backups.empty?

    changes = {}
    changes[:enabled] = ActiveModel::Type::Boolean.new.cast(input["enabled"]) if input.key?("enabled") && !input["enabled"].nil?
    if input["credential_id"].present?
      cred = app.organization&.credentials&.find_by(id: input["credential_id"])
      return Result.fail("Credential #{input['credential_id']} is not in #{app.name}'s organization") unless cred
      return Result.fail("Credential #{cred.name.inspect} has no S3 access key and secret; it cannot upload a backup") unless cred.storage_keys?
      if cred.object_storage? && !cred.verified?
        return Result.fail("Storage connection #{cred.name.inspect} has not passed its test yet; test it under Credentials first")
      end
      mismatch = backups.find { |b| !fits?(cred, b.provider) }
      if mismatch
        return Result.fail("Credential #{cred.name.inspect} (#{cred.provider}) cannot upload to backup #{mismatch.id}'s " \
                           "#{mismatch.provider} destination")
      end
      changes[:credential] = cred
    end

    if changes.any?
      Backup.transaction do
        backups.each do |backup|
          # Backup's after_save recalculates next_run_at only when `enabled`
          # actually changes, so re-enabling an enabled backup keeps a due run due.
          backup.update!(changes)
        end
      end
    end

    Result.ok({
      app: app.name,
      changed: changes.transform_values { |v| v.is_a?(Credential) ? v.name : v },
      backups: backups.map { |b| describe(b.reload) },
      storage_credentials: storage_choices(app),
      _organization: app.organization
    })
  rescue ActiveRecord::RecordInvalid => e
    Result.fail(e.record.errors.full_messages.join(", "))
  end

  private

  # A credential fits a destination when it carries what the vendor's endpoint
  # needs, such as R2's account id. The credential's KIND is not checked: R2 keys
  # are S3 keys, and this fleet stores them as `aws` credentials. An AWS key with
  # no account id still cannot be pointed at R2.
  # A storage connection brings its own vendor and bucket, and the backup follows it.
  def fits?(cred, provider)
    return true if cred.object_storage?

    vendor = BackupVendors[provider]
    return true unless vendor
    vendor.fields.all? { |field| field == :region || cred.public_send(field).present? }
  end

  def describe(backup)
    cred = backup.credential
    {
      id: backup.id,
      enabled: backup.enabled,
      status: backup.status,
      provider: backup.provider,
      bucket: backup.bucket_name,
      schedule: backup.schedule,
      last_run_at: backup.last_run_at&.iso8601,
      next_run_at: backup.next_run_at&.iso8601,
      last_error: backup.runs.recent.first&.error_message,
      restore_test: { status: backup.verification_status, at: backup.verified_at&.iso8601, detail: backup.verification_note },
      credential: cred && { id: cred.id, name: cred.name, provider: cred.provider,
                            has_access_key: cred.api_key.present?, has_secret: cred.api_secret.present?,
                            has_account_id: cred.account_id.present? }
    }
  end

  # The organization's credentials a backup could upload with, so a repoint can
  # name one without guessing.
  def storage_choices(app)
    BackupDefaults.storage_credentials(app.organization)
                  .map { |c| { id: c.id, name: c.name, provider: c.backup_provider, bucket: c.bucket_name,
                               verified: c.verified?, has_account_id: c.account_id.present? } }
  end
end
