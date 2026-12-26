# Taking your data along, and leaving.
class DeparturesController < ApplicationController
  before_action :require_owner!

  def show
    @refusal = OrganizationDeletion.refusal(current_organization)
    @only_one = current_user.organizations.one? && !current_admin?
  end

  def export
    name = current_organization.name.parameterize.presence || "organization"
    send_data JSON.pretty_generate(OrganizationExport.new(current_organization).to_h.as_json),
              filename: "conductor-#{name}-#{Date.current}.json", type: "application/json"
  end

  def destroy
    organization = current_organization
    unless params[:confirm_name].to_s.strip == organization.name
      return redirect_to departure_path, alert: "Type the organization's name to confirm."
    end

    user = current_user
    # One lock over both, or a checkout could open in between and be paid for nothing.
    Billing.lock(organization) do
      BillingCheckout.new(organization).settle! if Billing.enabled?
      OrganizationDeletion.new(organization).call(by: user, account: params[:account] == "1")
    end
    session.delete(:organization_id)
    if User.exists?(user.id)
      redirect_to root_path, notice: "#{organization.name} is deleted from Conductor."
    else
      reset_session
      redirect_to root_path, notice: "#{organization.name} and your account are deleted from Conductor."
    end
  rescue OrganizationDeletion::Refused, BillingCheckout::Refused => e
    redirect_to departure_path, alert: e.message
  rescue EdgeLock::Busy
    redirect_to departure_path, alert: "A change to its plan is still being made, so nothing was deleted. Please try again in a minute."
  rescue StripeClient::Error => e
    Rails.logger.error("[billing] could not settle organization #{organization.id}: #{e.message}")
    redirect_to departure_path, alert: "The payment system could not be reached, so nothing was deleted. Please try again in a few minutes."
  rescue ActiveRecord::InvalidForeignKey => e
    Rails.logger.error("[organization] #{organization.id} could not be deleted: #{e.message}")
    redirect_to departure_path, alert: "Something outside this organization still uses it, so nothing was deleted. Please contact support."
  end
end
