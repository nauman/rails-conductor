# Be sure to restart your server when you modify this file.

# Configure parameters to be partially matched (e.g. passw matches password) and filtered from the log file.
# Use this to limit dissemination of sensitive information.
# See the ActiveSupport::ParameterFilter documentation for supported notations and behaviors.
Rails.application.config.filter_parameters += [
  :passw, :email, :secret, :token, :_key, :crypt, :salt, :certificate, :otp, :ssn, :cvv, :cvc
]

# conductor_app private_http passes a caller's request through: its JSON `body`
# and the query string of its `path` are the caller's data (an email address to
# verify, say), not configuration. Filtered on both MCP transports.
Rails.application.config.filter_parameters += [
  /\Abody\z/,
  ->(key, value) { value.sub!(/\?.*/m, "?[FILTERED]") if key.to_s == "path" && value.is_a?(String) && value.include?("?") }
]
