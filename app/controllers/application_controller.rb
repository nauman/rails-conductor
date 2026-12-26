class ApplicationController < ActionController::Base
  include Passwordless::ControllerHelpers

  # Only allow modern browsers supporting webp images, web push, badges, import maps, CSS nesting, and CSS :has.
  allow_browser versions: :modern

  # Changes to the importmap will invalidate the etag for HTML responses
  stale_when_importmap_changes

  # Require authentication for all controllers except sign in
  before_action :authenticate_user!
  before_action :set_current_organization
  before_action :require_onboarding

  helper_method :current_user, :user_signed_in?, :current_admin?, :current_organization, :current_operator?, :current_can?

  # Owner-or-admin of the active org — the boundary for privileged operations and
  # for revealing secrets in views (OperatorPolicy is the single source).
  def current_operator?
    OperatorPolicy.operator?(current_user, current_organization)
  end

  # View-side capability check, so the UI stops offering controls the actor
  # cannot use. Same policy the controllers enforce — this hides, it never gates.
  def current_can?(capability)
    OperatorPolicy.can?(current_user, current_organization, capability)
  end

  rescue_from ActiveRecord::RecordNotFound do |_exception|
    respond_to do |format|
      format.html { render file: Rails.public_path.join("404.html"), status: :not_found, layout: false }
      format.json { render json: { error: "Not found" }, status: :not_found }
    end
  end

  rescue_from ActionController::RoutingError do |_exception|
    respond_to do |format|
      format.html { render file: Rails.public_path.join("404.html"), status: :not_found, layout: false }
      format.json { render json: { error: "Not found" }, status: :not_found }
    end
  end

  def current_user
    @current_user ||= authenticate_by_session(User)
  end

  def user_signed_in?
    current_user.present?
  end

  def current_admin?
    current_user&.admin?
  end

  def current_organization
    Current.organization
  end

  # Establish the active organization for the request. Self-heals users created
  # before orgs existed by ensuring they have a personal org.
  def set_current_organization
    return unless current_user

    Current.user = current_user
    current_user.ensure_personal_organization!
    Current.organization =
      current_user.organizations.find_by(id: session[:organization_id]) ||
      current_user.organizations.first
  end

  # Route users with an un-onboarded org through the first-run flow. For a
  # self-signed-up org the card check comes first (plan 02 § 3 step 3a), and a
  # suspended org reaches nothing at all.
  # Paths reachable before the card check: signing in/out, sign-up itself, and the
  # card step. NOT the rest of /onboarding — registering a server is real work.
  CARD_EXEMPT = %r{\A/(onboarding/card|users/sign|signup)(/|\z)}
  ONBOARDING_EXEMPT = %r{\A/(onboarding|billing|users/sign|signup)(/|\z)}

  def require_onboarding
    return unless current_user && current_organization

    if current_organization.suspended? && !current_admin?
      return if request.path.start_with?("/users/sign")

      return render(template: "organizations/suspended", status: :forbidden)
    end
    return if request.path.match?(CARD_EXEMPT)
    return redirect_to(card_check_path) if current_organization.card_check_required?
    return if request.path.match?(ONBOARDING_EXEMPT)
    return if current_organization.onboarded?

    redirect_to onboarding_path
  end

  def authenticate_user!
    return if request.path.start_with?("/users/sign")
    return if user_signed_in?

    session[:return_to] = request.fullpath if request.get?
    redirect_to user_sign_in_path, alert: "Please sign in to continue."
  end

  def require_admin!
    return if current_admin?

    redirect_to root_path, alert: "Admin access required."
  end

  # Owner-or-admin gate for privileged operations (running scripts, provisioning,
  # OS updates) — arbitrary command execution over a server's SSH identity is not
  # a plain-member capability.
  def require_owner!
    return if current_admin?
    return if current_organization&.owner?(current_user)

    redirect_to root_path, alert: "This action requires an organization owner."
  end
end
