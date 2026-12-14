# Conductor's stable Kamal DSL. Callers depend on these domain operations, not
# Kamal's CLI grammar. Only this gateway is allowed to translate them into the
# version-specific KamalCommand syntax.
class KamalGateway
  def initialize(destination: nil)
    KamalCommand.assert_supported!
    @commands = KamalCommand.new(destination: destination)
  end

  def exec_live(command, interactive: false, version: nil)
    @commands.app_exec(command, interactive: interactive, version: version)
  end
  def logs(lines:, role: nil) = @commands.app_logs(lines: lines, role: role)
  def details = @commands.app_details
  def edge_proxy(action) = @commands.proxy(action)
  def maintenance(message: nil) = @commands.app_maintenance(message: message)
  def live = @commands.app_live
  def boot = @commands.app_boot
  def stop = @commands.app_stop
  def deploy = @commands.deploy
  def build_release = @commands.build_push
  def deploy_prebuilt = @commands.deploy(skip_push: true)
  def rollback(version) = @commands.rollback(version)
  def release_lock = @commands.lock_release
  def resolved_config = @commands.config
end
