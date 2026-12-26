# The public pages about the service: what it costs, and the terms. Read without signing in.
class PagesController < ApplicationController
  skip_before_action :authenticate_user!
  skip_before_action :require_onboarding
  before_action :require_legal!, only: [ :terms, :privacy ]

  def pricing
    return not_found unless Billing.enabled?

    @interval = Plan::INTERVALS.include?(params[:interval]) ? params[:interval] : "month"
  end

  def terms; end
  def privacy; end

  private

  # An admin can read the draft before it is public.
  def require_legal!
    @draft = !Site.legal_ready?
    not_found if @draft && !current_admin?
  end

  def not_found = render(file: Rails.public_path.join("404.html"), status: :not_found, layout: false)
end
