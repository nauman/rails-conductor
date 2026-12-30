require_relative "fake_caddy_host"

# A server with Docker, Caddy and the app's containers. It keeps state, so a test asks
# who serves the visitors and what still runs, and not which commands were sent.
class FakeCaddyBox
  Container = Struct.new(:id, :name, :service, :port, :running, :open, keyword_init: true)

  attr_reader :caddy, :containers, :events
  attr_accessor :broken_ports, :edge_broken_for, :gate_refuses, :on_move

  def initialize(routes)
    @caddy = FakeCaddyHost.new(routes)
    @containers = []
    @events = []
    @broken_ports = []
    @lock = Mutex.new
  end

  def error = @caddy.error

  def run(name, port, service: "appone")
    raise "port #{port} is taken" if containers.any? { |c| c.running && c.port == port }

    containers << Container.new(id: "id#{containers.size + 1}", name:, service:, port:, running: true, open: false)
    containers.last
  end

  def on(port) = containers.find { |c| c.running && c.port == port }
  def answers?(port) = on(port).present? && broken_ports.exclude?(port)
  def visitors_on = caddy.upstreams.transform_values { |dial| dial.to_s[/\d+\z/].to_i }

  def execute_with_status(command, input: nil, timeout: nil)
    @lock.synchronize { answer(command) }
  end

  private

  def answer(command)
    case command
    when /conductor-watch/
      events << :watched
      ok
    when /docker ps/
      lines = containers.select(&:running).map { |c| "#{c.id}|#{c.name}|#{c.service}|127.0.0.1:#{c.port}->3000/tcp" }
      ok(lines.join("\n"))
    when /docker exec (\S+)/
      return failure if gate_refuses

      exec_in(containers.find { |c| c.id == $1 }, command)
    when /docker stop -t 30 (\S+)/
      containers.find { |c| c.id == $1 }.running = false
      ok
    when /docker start (\S+)/
      containers.find { |c| c.id == $1 }.running = true
      ok
    when /ss -ltnH/
      port = command[/sport = :(\d+)/, 1].to_i
      ok(on(port) ? "LISTEN 0 0 127.0.0.1:#{port}" : "")
    when /conductor-warm/
      port = command[%r{127\.0\.0\.1:(\d+)}, 1].to_i
      answers?(port) ? ok("ready") : failure
    when /--resolve/
      port = visitors_on.values.first
      ok(answers?(port) && edge_broken_for != port ? "200" : "502")
    when %r{http://127\.0\.0\.1:(\d+)/up}
      ok(answers?($1.to_i) ? "200" : "000")
    else
      before = visitors_on
      result = caddy.execute_with_status(command)
      if visitors_on != before
        events << :moved
        on_move&.call
      end
      result
    end
  end

  def exec_in(container, command)
    return ok unless command.include?(SideBySideRelease::GATE)
    return container.open ? ok : failure unless command.include?("touch")

    container.open = true
    events << :opened
    ok
  end

  def ok(output = "") = { success: true, exit_code: 0, output:, stdout: output, stderr: "" }
  def failure = { success: false, exit_code: 1, output: "", stdout: "", stderr: "failed" }
end
