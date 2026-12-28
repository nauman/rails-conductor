require "erb"
require "yaml"

# Conductor's own config/deploy.yml, rendered the way kamal renders it, so tests can
# assert the timeout chain the live request actually passes through.
module DeployContract
  module_function

  def config
    YAML.safe_load(ERB.new(Rails.root.join("config/deploy.yml").read).result)
  end

  def proxy_response_timeout = Integer(config.dig("proxy", "response_timeout"))

  def clear_env = config.dig("env", "clear") || {}
end
