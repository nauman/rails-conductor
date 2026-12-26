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
  def update
    find_connection
    @connection.assign_attributes(connection_params)
    save_and_test(:edit)
  end

  private

  def connections = current_organization.credentials.where(provider: Credential::STORAGE_PROVIDER)

  def find_connection
    @connection = connections.find(params[:id])
    @vendor = @connection.vendor
  end

  # Saved even when the test fails, so nobody pastes a secret twice to fix a typo in the
  # region. Nothing uses a connection that has not passed.
  def save_and_test(form)
    return render form, status: :unprocessable_entity unless @connection.save

    if (problem = @connection.verify_storage!)
      redirect_to edit_storage_connection_path(@connection), alert: "Saved, but it does not work yet. #{problem}"
    else
      redirect_to backups_path, notice: "#{@connection.name} works: Conductor wrote, read, listed and deleted a test file there."
    end
  end

  def connection_params(*also)
    params.require(:credential).permit(:name, :api_key, :api_secret, :account_id, :jurisdiction, :region, :endpoint, *also)
  end
end
