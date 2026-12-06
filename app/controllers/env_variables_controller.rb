class EnvVariablesController < ApplicationController
  include OperatorOnly
  before_action :set_app
  before_action :set_env_variable, only: [ :update, :destroy ]

  def create
    scope = params.dig(:env_variable, :scope).to_s == EnvVariable::MIGRATION ? EnvVariable::MIGRATION : EnvVariable::RUNTIME
    vars = scope == EnvVariable::MIGRATION ? @app.migration_env_variables : @app.env_variables
    @env_variable = vars.build(env_variable_params)

    if @env_variable.save
      redirect_to app_path(@app, anchor: "env-vars"), notice: "Environment variable added."
    else
      redirect_to app_path(@app, anchor: "env-vars"), alert: @env_variable.errors.full_messages.join(", ")
    end
  end

  def update
    if @env_variable.update(env_variable_params)
      redirect_to app_path(@app, anchor: "env-vars"), notice: "Environment variable updated."
    else
      redirect_to app_path(@app, anchor: "env-vars"), alert: @env_variable.errors.full_messages.join(", ")
    end
  end

  def destroy
    @env_variable.destroy
    redirect_to app_path(@app, anchor: "env-vars"), notice: "Environment variable removed."
  end

  private

  def set_app
    # Scope through the current org so a foreign app id 404s instead of letting
    # a member read/write another tenant's env vars.
    @app = current_organization.apps.find(params[:app_id])
  end

  def set_env_variable
    # Either scope: a migration-only key is removed and edited from the same list.
    @env_variable = EnvVariable.where(app_id: @app.id).find(params[:id])
  end

  def env_variable_params
    params.require(:env_variable).permit(:key, :value, :secret)
  end
end
