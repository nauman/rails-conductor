class UsersController < ApplicationController
  before_action :require_admin!
  before_action :set_user, only: [:destroy, :toggle_admin]

  def index
    @users = User.order(created_at: :asc)
  end

  def create
    email = params[:email].to_s.downcase.strip
    @user = User.new(email: email, admin: params[:admin] == "1")

    if @user.save
      @user.ensure_personal_organization!(vouched_for: true)
      redirect_to users_path, notice: "User #{email} added."
    else
      redirect_to users_path, alert: @user.errors.full_messages.join(", ")
    end
  end

  def destroy
    if @user == current_user
      redirect_to users_path, alert: "You cannot remove yourself."
    elsif remove(@user)
      redirect_to users_path, notice: "User removed."
    else
      # User refuses to be deleted while it is the last owner of an org —
      # otherwise the cascade would silently leave that org unmanageable.
      redirect_to users_path, alert: @user.errors.full_messages.to_sentence
    end
  end

  def toggle_admin
    if @user == current_user
      redirect_to users_path, alert: "You cannot change your own admin status."
    else
      @user.update(admin: !@user.admin?)
      Rails.logger.warn("[audit] toggle_admin user=#{@user.id} admin=#{@user.admin?} by=#{current_user.id}")
      redirect_to users_path, notice: "#{@user.email} is now #{@user.admin? ? 'an admin' : 'a member'}."
    end
  end

  private

  def set_user
    @user = User.find(params[:id])
  end

  # An added account gets an organization with it. While nobody has used that, it goes with
  # the account: a mistyped address must not be there for ever as the last owner of nothing.
  def remove(user)
    User.transaction do
      user.orphaned_organizations.each do |organization|
        # Read again under the lock: its owner can be setting it up at this very moment.
        organization.with_lock { organization.destroy! if organization.never_used? }
      end
      user.reload.destroy || raise(ActiveRecord::Rollback)
    end
  rescue ActiveRecord::InvalidForeignKey
    user.errors.add(:base, "This account is still used by something, so it was not removed")
    false
  end
end
