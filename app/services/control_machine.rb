# The machine Conductor itself runs on, as a place to build images.
#
# Conductor's own container has the Docker client but no daemon (see the Dockerfile), so
# a build "here" works only where someone gave it one. Asked, never assumed.
class ControlMachine
  TIMEOUT = 5
  # Pages ask as well. Short, so that a daemon that restarts is not a no for long.
  REMEMBERED_FOR = 1.minute

  class << self
    def builds_images?
      return @answer if @asked_at&.after?(REMEMBERED_FOR.ago)

      @answer = ask
      @asked_at = Time.current
      @answer
    end

    def ask(shell: LocalShell.new)
      shell.run("docker", "version", "--format", "{{.Server.Version}}", timeout: TIMEOUT).success?
    end
  end
end
