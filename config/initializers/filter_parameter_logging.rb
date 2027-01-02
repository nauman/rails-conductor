# Be sure to restart your server when you modify this file.

# Configure parameters to be partially matched (e.g. passw matches password) and filtered from the log file.
# Use this to limit dissemination of sensitive information.
# See the ActiveSupport::ParameterFilter documentation for supported notations and behaviors.
Rails.application.config.filter_parameters += [
  :passw, :email, :secret, :token, :_key, :crypt, :salt, :certificate, :otp, :ssn, :cvv, :cvc
]

# conductor_app runner's `command` may have a secret typed into it. Its record is
# AppCommandRun, where stored secrets are hidden.
Rails.application.config.filter_parameters += [ /(\A|\[|%5B)command(\z|\]|%5D)/i ]

# conductor_app private_http passes a caller's request through: its JSON `body`
# and the query string of its `path` are the caller's data (an email address to
# verify, say), not configuration. Filtered on both MCP transports.
Rails.application.config.filter_parameters += [
  # `body`, or `input[body]` / `params[arguments][body]` as a query-string key.
  # Request#filtered_path matches the raw key, brackets still %-encoded.
  /(\A|\[|%5B)body(\]|%5D)?\z/i,
  lambda do |key, value|
    next unless key.to_s.match?(/(\A|\[|%5B)path(\]|%5D)?\z/i) && value.is_a?(String)

    # In a raw query string the "?" arrives encoded as %3F.
    value.sub!(/(\?|%3F).*/mi, "?[FILTERED]")
  end
]
