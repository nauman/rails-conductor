# Bringing a backup back into the app's database, and what is kept from before.
class BackupRestoresController < ApplicationController
  include OperatorOnly
  owner_only :destroy, :new, :create, :switch, :copy
  before_action :set_backup
  before_action :set_restore, only: [ :switch, :copy ]
  rescue_from BackupRestorer::Failed, with: ->(error) { redirect_to @backup, alert: error.message }

  def new
    problem = BackupRestorer.refusal(@backup.app)
    raise BackupRestorer::Failed, problem if problem

    @run = find_run(params[:run_id])
  end

  def create
    @run = find_run(params[:run_id])
    unless params[:confirm_name].to_s.strip == @backup.app&.name
      flash.now[:alert] = "Type the app's name to confirm."
      return render :new, status: :unprocessable_entity
    end

    BackupRestorer.start!(@run, user: current_user)
    redirect_to @backup, notice: "Restoring. This page shows each step."
  end

  def switch
    BackupRestorer.new(@restore).switch_to_copy!
    redirect_to @backup, notice: @restore.detail
  end

  def copy
    BackupRestorer.new(@restore).delete_copy!(params[:copy])
    redirect_to @backup, notice: "The kept copy is deleted."
  end

  private

  def set_backup = @backup = current_organization.backups.find(params[:backup_id])
  def set_restore = @restore = @backup.restores.find(params[:id])

  def find_run(id)
    BackupRestorer.restorable(@backup).find { |run| run.id == id.to_i } ||
      raise(BackupRestorer::Failed, "That dump is not one that can be restored.")
  end
end
