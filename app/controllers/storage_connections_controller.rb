# Connecting the bucket backups go to: choose a service, give its keys, and hear at once
# whether they work. The connection is a credential, so it has a credential's rules.
class StorageConnectionsController < ApplicationController
  include OperatorOnly
  operator_only_all_actions!
  owner_only_controller! :credentials

  def new
    @vendor = BackupVendors.s3_compatible.find { |vendor| vendor.key == params[:vendor] }
    return render :choose unless @vendor

    @connection = connections.new(storage_vendor: @vendor.key, region: @vendor.default_region, name: @vendor.label)
  end

  def create
    @connection = connections.new(connection_params(:storage_vendor, :bucket_name))
    @vendor = @connection.vendor
    return redirect_to new_storage_connection_path unless @vendor

    save_and_test(:new)
  end

  def edit
    find_connection
  end

  # Another bucket is another connection: the backups made so far are in this one.
  #
  # Those backups use it as it is stored here, tonight as well. So what works is replaced only
  # by something that passed the test.
  def update
    find_connection
    works = @connection.verified?
    @connection.assign_attributes(connection_params)
    return save_and_test(:edit) unless @connection.identity_changed? && @connection.valid?

    if works
      result = StorageCheck.new(@connection).call
      return refuse("this does not work: #{result.message}") unless result.ok?
    end

    # The test takes seconds. Together with what somebody else saved meanwhile, it is
    # untested. And what did not work when it was opened can work by now.
    @connection.transaction do
      next refuse("somebody else changed or tested this connection meanwhile. Open it again.") unless @connection.as_read?("verified_at")

      works ? save_and_test(:edit, result) : @connection.save!
    end
    save_and_test(:edit) unless performed?
  end

  private

  def refuse(reason)
    flash.now[:alert] = "Nothing was changed, because #{reason}"
    render :edit, status: :unprocessable_entity
  end

  def connections = current_organization.credentials.where(provider: Credential::STORAGE_PROVIDER)

  def find_connection
    @connection = connections.find(params[:id])
    @vendor = @connection.vendor
  end

  # Saved even when the test fails, so nobody pastes a secret twice to fix a typo in the
  # region. No new backup takes a connection that has not passed.
  # result: of the test, when these very values just had it.
  def save_and_test(form, result = nil)
    return render form, status: :unprocessable_entity unless @connection.save

    if (problem = @connection.verify_storage!(check: (-> { result } if result)))
      redirect_to edit_storage_connection_path(@connection), alert: "Saved, but it does not work yet. #{problem}"
    else
      redirect_to backups_path, notice: "#{@connection.name} works: Conductor wrote, read, listed and deleted a test file there."
    end
  end

  def connection_params(*also)
    params.require(:credential).permit(:name, :api_key, :api_secret, :account_id, :jurisdiction, :region, :endpoint, *also)
  end
end
