module Admin
  class OrganizationsController < BaseController
    def index
      @organizations = Organization.includes(:users).order(:name)
    end

    def show
      @organization = Organization.find(params[:id])
    end

    def new
      @organization = Organization.new
    end

    # A new outside customer: its own empty org, and an invitation to its owner.
    # Never an invitation into an existing org — that would show them its servers.
    def create
      @owner_email = customer_params[:owner_email].to_s.downcase.strip
      @organization = Organization.new(name: customer_params[:name])
      unless @owner_email.match?(URI::MailTo::EMAIL_REGEXP)
        @organization.errors.add(:base, "Owner email is not a valid address")
        return render :new, status: :unprocessable_entity
      end

      organization, invitation = Organization.create_customer!(name: customer_params[:name], owner_email: @owner_email, by: current_user)
      InvitationMailer.invite(invitation).deliver_later
      redirect_to admin_organization_path(organization), notice: "#{organization.name} created. Invitation sent to #{invitation.email}."
    rescue ActiveRecord::RecordInvalid => e
      @organization.errors.add(:base, e.record.errors.full_messages.to_sentence)
      render :new, status: :unprocessable_entity
    end

    def resend_invitations
      organization = Organization.find(params[:id])
      pending = organization.invitations.pending.to_a
      pending.each { |invitation| InvitationMailer.invite(invitation).deliver_later }
      redirect_to admin_organization_path(organization), notice: "Sent again to #{pending.map(&:email).to_sentence}."
    end

    def customer
      organization = Organization.find(params[:id])
      organization.treat_as_customer!(by: current_user)
      redirect_to admin_organization_path(organization), notice: "#{organization.name} is now a customer. Its servers must be verified before Conductor connects again."
    rescue Organization::SourceChangeRefused => e
      redirect_to admin_organization_path(params[:id]), alert: e.message
    end

    def team
      organization = Organization.find(params[:id])
      # A checkout still open could be paid afterwards, and nobody would look at it any more.
      # One lock over both, so that no other opens in between.
      Billing.lock(organization) do
        BillingCheckout.new(organization).settle! if Billing.applies_to?(organization)
        organization.treat_as_team!(by: current_user)
      end
      redirect_to admin_organization_path(organization), notice: "#{organization.name} is now trusted as your own team."
    rescue Organization::SourceChangeRefused => e
      redirect_to admin_organization_path(params[:id]), alert: e.message
    rescue BillingCheckout::Refused, StripeClient::Error, EdgeLock::Busy => e
      Rails.logger.warn("[billing] organization #{params[:id]} stays a customer: #{e.message}")
      redirect_to admin_organization_path(params[:id]), alert: "Nothing was changed, because its billing could not be settled. " \
                                                               "Cancel its subscription in Stripe, or try again in a minute."
    end

    # A plan without Stripe: a pilot customer invoiced by hand, or a gift.
    def plan
      organization = Organization.find(params[:id])
      plan = Plan.find(params[:complimentary_plan])
      if plan && organization.subscription&.live?
        return redirect_to admin_organization_path(organization), alert: "Stripe is charging #{organization.name}. Cancel that subscription first."
      end

      organization.update!(complimentary_plan: plan&.key, complimentary_until: (params[:complimentary_until].presence if plan))
      redirect_to admin_organization_path(organization), notice: plan ? "#{organization.name} has the #{plan.name} plan without paying." : "#{organization.name} no longer has a free plan."
    end

    # Plan 02 § 5.3: an admin can always demote or suspend. Suspension revokes
    # tokens and OAuth grants; SshConnection then refuses the org's servers.
    def suspend
      organization = Organization.find(params[:id])
      organization.suspend!(by: current_user, reason: "admin")
      redirect_to admin_organization_path(organization), notice: "#{organization.name} is suspended."
    end

    # Back to `new`, never straight to `trusted`: a reinstated org earns trust
    # again through the same promotion rule. Its revoked tokens stay revoked.
    def reinstate
      organization = Organization.find(params[:id])
      organization.change_trust!(organization.self_signed_up? ? "new" : "trusted", reason: "admin reinstate", by: current_user)
      redirect_to admin_organization_path(organization), notice: "#{organization.name} is reinstated as #{organization.trust_level}."
    end

    private

    def customer_params
      params.require(:organization).permit(:name, :owner_email)
    end
  end
end
