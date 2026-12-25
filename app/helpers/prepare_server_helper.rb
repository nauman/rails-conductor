module PrepareServerHelper
  # What each step of a run is called on the page. HardenServer's steps are shown as
  # the one thing they are to the reader.
  PREPARE_STEPS = {
    "Check the server" => %w[check],
    "Install the basics" => %w[packages],
    "Install Docker" => %w[docker],
    "Create the deploy user" => %w[guard provision verify_deploy_sudo grant_sudo_wrappers],
    "Turn on the firewall, close root and password logins" => %w[firewall close_db ssh_harden reached],
    "Start the web proxy" => %w[proxy]
  }.freeze

  # [label, :done | :failed | :running | :waiting] for every line, in order.
  def prepare_progress(server)
    outcomes = server.prepare_steps.to_h { |s| [ s["step"], s["ok"] ] }
    current = server.prepare_running?
    PREPARE_STEPS.map do |label, names|
      state = if names.any? { |n| outcomes[n] == false } then :failed
      elsif names.all? { |n| outcomes[n] } then :done
      elsif current then :running
      else :waiting
      end
      current = false if state == :running
      [ label, state ]
    end
  end
end
