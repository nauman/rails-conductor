require "shellwords"

# Rebuilds the `docker create` for a running kamal-proxy from what Docker reports
# about it, so an image update keeps the same name, network, ports, volumes,
# restart policy, log options and run command.
#
# It FAILS CLOSED. Anything set on the container that this class does not
# reproduce is listed in #unsupported, and an update refuses while that list is
# non-empty. The alternative — reproduce what we recognise and silently drop the
# rest — would bring the proxy back without, say, a capability or a DNS setting
# it was started with, and the difference would show up as a routing fault far
# from the update that caused it.
#
# Settings are compared against the IMAGE's own config, not against Docker's
# defaults: an image's Env, User, Cmd and labels arrive on every container made
# from it, and only what the container adds on top was chosen by whoever ran it.
class KamalProxyRunSpec
  Network = Struct.new(:name, :aliases, keyword_init: true)

  # Marks a container as made by one proxy update run, so its own rollback can
  # remove it on proof rather than on a guess. Never carried over to the next.
  RUN_LABEL = "io.conductor.proxy-update".freeze

  # Docker's own default; anything else was asked for.
  DEFAULT_SHM_SIZE = 67_108_864

  # HostConfig fields that must hold their default. A value here means the
  # container was started with an option this class would drop.
  MUST_BE_DEFAULT = %w[
    Privileged CapAdd CapDrop Devices DeviceRequests DeviceCgroupRules ExtraHosts
    Dns DnsOptions DnsSearch SecurityOpt Memory MemoryReservation MemorySwap
    NanoCpus CpuShares CpuQuota CpuPeriod CpusetCpus CpusetMems PidsLimit PidMode
    UTSMode UsernsMode Sysctls Tmpfs ReadonlyRootfs Ulimits Init GroupAdd
    PublishAllPorts Links VolumesFrom OomKillDisable CgroupParent Cgroup
    BlkioWeight OomScoreAdj Isolation StorageOpt AutoRemove
  ].freeze

  attr_reader :name, :unsupported, :cmd

  def initialize(container, image)
    @c = container || {}
    @image = image || {}
    @config = @c["Config"] || {}
    @host = @c["HostConfig"] || {}
    @image_config = @image["Config"] || @image["ContainerConfig"] || {}
    @name = @c["Name"].to_s.delete_prefix("/")
    @cmd = Array(@config["Cmd"])
    @unsupported = []
    analyse
  end

  def reproducible? = @unsupported.empty?

  # The repository the running image came from, without its tag.
  def repository
    ref = @config["Image"].to_s
    ref = ref.split("@").first
    last_colon = ref.rindex(":")
    last_colon && ref[last_colon..] !~ %r{/} ? ref[0...last_colon] : ref
  end

  def tag
    ref = @config["Image"].to_s.split("@").first
    last_colon = ref.rindex(":")
    last_colon && ref[last_colon..] !~ %r{/} ? ref[(last_colon + 1)..] : "latest"
  end

  def image_id = @c["Image"].to_s

  def container_id = @c["Id"].to_s

  def primary_network = @primary&.name

  def extra_networks = @networks.reject { |n| n.name == @primary&.name }

  # argv for `docker create`, ending in the image and the run command.
  # The run command with kamal-proxy's idle keep-alive limit set to `seconds`,
  # replacing any limit it already carries.
  def cmd_with_idle_timeout(seconds)
    out = []
    skip = false
    @cmd.each do |arg|
      if skip then skip = false
      elsif arg == "--idle-timeout" then skip = true
      elsif !arg.start_with?("--idle-timeout=") then out << arg
      end
    end
    out + [ "--idle-timeout=#{Integer(seconds)}s" ]
  end

  def create_argv(image_ref, run_label: nil, cmd: nil)
    argv = %w[docker create --name] + [ @name ]
    if @primary
      argv += [ "--network", @primary.name ]
      @primary.aliases.each { |a| argv += [ "--network-alias", a ] }
    end
    argv += [ "--restart", @restart ] if @restart
    @publish.each { |p| argv += [ "--publish", p ] }
    @volumes.each { |v| argv += [ "--volume", v ] }
    argv += [ "--log-driver", @log_driver ] if @log_driver
    @log_opts.each { |o| argv += [ "--log-opt", o ] }
    argv += [ "--user", @user ] if @user
    argv += [ "--workdir", @workdir ] if @workdir
    argv += [ "--hostname", @hostname ] if @hostname
    argv += [ "--ipc", @ipc ] if @ipc
    argv += [ "--stop-signal", @stop_signal ] if @stop_signal
    argv += [ "--stop-timeout", @stop_timeout.to_s ] unless @stop_timeout.nil?
    @labels.each { |l| argv += [ "--label", l ] }
    argv += [ "--label", "#{RUN_LABEL}=#{run_label}" ] if run_label
    argv + [ image_ref ] + (cmd || @cmd)
  end

  def create_command(image_ref, run_label: nil, cmd: nil) = Shellwords.join(create_argv(image_ref, run_label: run_label, cmd: cmd))

  # target: a container reference. "$NEW_CID" is passed through unquoted so the
  # host script expands it; anything else is escaped.
  def connect_commands(target: nil)
    ref = target == "$NEW_CID" ? '"$NEW_CID"' : Shellwords.escape(target || @name)
    extra_networks.map do |n|
      argv = [ "docker", "network", "connect" ]
      n.aliases.each { |a| argv += [ "--alias", a ] }
      "#{Shellwords.join(argv + [ n.name ])} #{ref}"
    end
  end

  # [ip, port] the host reaches a container port on, for probing. nil when the
  # port is not published on IPv4.
  def host_address_for(container_port)
    binding = Array(@host.dig("PortBindings", "#{container_port}/tcp")).find do |b|
      ip = b["HostIp"].to_s
      ip.empty? || ip.match?(/\A\d{1,3}(\.\d{1,3}){3}\z/)
    end
    return nil unless binding

    ip = binding["HostIp"].to_s
    ip = "127.0.0.1" if ip.empty? || ip == "0.0.0.0"
    [ ip, binding["HostPort"].to_s ]
  end

  def summary
    {
      name: @name,
      image: @config["Image"],
      image_id: image_id,
      running: @c.dig("State", "Running") == true,
      started_at: @c.dig("State", "StartedAt"),
      network: @primary&.name,
      extra_networks: extra_networks.map(&:name),
      ports: @publish,
      volumes: @volumes,
      restart: @restart,
      log: { driver: @log_driver || "json-file", options: @log_opts },
      run_command: redacted_cmd,
      env_names: env_names,
      added_env_names: added_env.map { |e| e.split("=", 2).first },
      reproducible: reproducible?,
      unsupported: @unsupported
    }
  end

  private

  def analyse
    analyse_network
    @restart = restart_flag
    @publish = publish_flags
    @volumes = volume_flags
    analyse_log
    analyse_config
    analyse_host_config
  end

  def analyse_network
    mode = @host["NetworkMode"].to_s
    @networks = (@c.dig("NetworkSettings", "Networks") || {}).map do |net, data|
      data ||= {}
      unsupported!("network #{net} pins a static address") if data["IPAMConfig"].present? &&
        data["IPAMConfig"].values.any?(&:present?)
      Network.new(name: net, aliases: user_aliases(data["Aliases"]))
    end

    if mode.start_with?("container:")
      unsupported!("network mode #{mode} shares another container's network")
    elsif mode.empty? || mode == "default"
      @primary = @networks.find { |n| n.name == "bridge" } || Network.new(name: "bridge", aliases: [])
    else
      @primary = @networks.find { |n| n.name == mode } || Network.new(name: mode, aliases: [])
    end
  end

  # Docker adds the container's own short id as an alias; that one is not chosen.
  def user_aliases(aliases)
    short = @c["Id"].to_s[0, 12]
    Array(aliases).reject { |a| a == short || a == @c["Id"] }
  end

  def restart_flag
    policy = @host["RestartPolicy"] || {}
    case policy["Name"].to_s
    when "", "no" then nil
    when "on-failure"
      max = policy["MaximumRetryCount"].to_i
      max.positive? ? "on-failure:#{max}" : "on-failure"
    else policy["Name"]
    end
  end

  def publish_flags
    (@host["PortBindings"] || {}).sort.flat_map do |container_port, bindings|
      Array(bindings).map do |b|
        ip = b["HostIp"].to_s
        ip = "[#{ip}]" if ip.include?(":") && !ip.start_with?("[")
        [ ip.presence, b["HostPort"].presence, container_port ].compact.join(":")
      end
    end
  end

  def volume_flags
    Array(@c["Mounts"]).filter_map do |m|
      source = case m["Type"]
      when "volume" then m["Name"]
      when "bind" then m["Source"]
      else
        unsupported!("mount at #{m['Destination']} is of type #{m['Type']}")
        next
      end
      # Propagation and SELinux relabelling are options this class does not
      # carry, so a mount that uses them is refused rather than flattened.
      unless [ nil, "", "rprivate" ].include?(m["Propagation"]) || m["Type"] == "volume"
        unsupported!("mount at #{m['Destination']} uses #{m['Propagation']} propagation")
      end
      # Docker reports "z" on every named volume; only a bind's relabel was asked for.
      unsupported!("mount at #{m['Destination']} has mode #{m['Mode']}") if m["Type"] == "bind" && m["Mode"].to_s.match?(/[zZ]/)
      [ source, m["Destination"], (m["RW"] == false ? "ro" : nil) ].compact.join(":")
    end
  end

  def analyse_log
    log = @host["LogConfig"] || {}
    driver = log["Type"].to_s
    @log_driver = driver.present? && driver != "json-file" ? driver : nil
    @log_opts = (log["Config"] || {}).sort.map { |k, v| "#{k}=#{v}" }
  end

  def analyse_config
    @user = @config["User"].to_s != @image_config["User"].to_s ? @config["User"].presence : nil
    unsupported!("user was cleared from the image's #{@image_config['User']}") if @user.nil? &&
      @config["User"].to_s != @image_config["User"].to_s
    @workdir = @config["WorkingDir"].to_s != @image_config["WorkingDir"].to_s ? @config["WorkingDir"].presence : nil

    short = @c["Id"].to_s[0, 12]
    @hostname = @config["Hostname"].present? && @config["Hostname"] != short ? @config["Hostname"] : nil
    unsupported!("domainname is set") if @config["Domainname"].present?

    image_labels = @image_config["Labels"] || {}
    @labels = (@config["Labels"] || {}).reject { |k, v| image_labels[k] == v || k == RUN_LABEL }.sort.map { |k, v| "#{k}=#{v}" }

    # Environment is refused rather than reproduced: a value would have to be
    # written into the host-side script, and the report must never print one.
    unsupported!("environment variables are set on the container: #{added_env.map { |e| e.split('=', 2).first }.join(', ')}") if added_env.any?

    unsupported!("entrypoint differs from the image's") if Array(@config["Entrypoint"]) != Array(@image_config["Entrypoint"])
    unsupported!("healthcheck differs from the image's") if @config["Healthcheck"].present? &&
      @config["Healthcheck"] != @image_config["Healthcheck"]
    @stop_signal = @config["StopSignal"].presence if @config["StopSignal"].to_s != @image_config["StopSignal"].to_s
    @stop_timeout = @config["StopTimeout"] unless @config["StopTimeout"].nil?
    unsupported!("the container runs with a TTY or open stdin") if @config["Tty"] || @config["OpenStdin"]
    unsupported!("the container has no run command") if @cmd.empty?
  end

  def analyse_host_config
    MUST_BE_DEFAULT.each do |field|
      value = @host[field]
      next if value.nil? || value == false || value == 0 || value == "" || value == [] || value == {}
      next if field == "Cgroup" && value.to_s.empty?

      unsupported!("#{field} is set")
    end
    unsupported!("ShmSize is set") if @host["ShmSize"].present? && @host["ShmSize"].to_i != DEFAULT_SHM_SIZE
    unsupported!("runtime #{@host['Runtime']}") if @host["Runtime"].present? && @host["Runtime"] != "runc"
    unsupported!("IpcMode #{@host['IpcMode']}") unless [ nil, "", "private", "shareable" ].include?(@host["IpcMode"])
    # Explicit, so a daemon whose default differs cannot change it on recreate.
    @ipc = @host["IpcMode"].presence
    unsupported!("the container is not running") unless @c.dig("State", "Running") == true
  end

  def added_env
    @added_env ||= Array(@config["Env"]) - Array(@image_config["Env"])
  end

  def env_names = Array(@config["Env"]).map { |e| e.split("=", 2).first }

  SECRETISH = /token|secret|password|passwd|key|credential/i

  # Run flags are not secrets by design, but a value after a secret-looking flag
  # is printed as [redacted] all the same: a report gets copied into chat.
  def redacted_cmd
    out = []
    redact_next = false
    @cmd.each do |arg|
      if redact_next
        out << "[redacted]"
        redact_next = false
      elsif arg.start_with?("--") && arg.match?(SECRETISH)
        flag, value = arg.split("=", 2)
        if value
          out << "#{flag}=[redacted]"
        else
          out << arg
          redact_next = true
        end
      else
        out << arg
      end
    end
    out
  end

  def unsupported!(reason) = @unsupported << reason
end
