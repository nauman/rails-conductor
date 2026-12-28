require "shellwords"

# A docker app's container beyond its environment: an image that somebody else
# publishes, storage that outlives a release, and limits.
#
# Every container of the app gets the same flags: a release, its candidate, a one-off
# migration and a rollback. They come from here so that no path can forget one — a
# rollback without its volume would start an app that looks empty.
module ContainerSettings
  extend ActiveSupport::Concern

  # registry.example.com:5000/team/app:1.2@sha256:…  The tag or digest is required:
  # without one Docker means `latest`, which is a different program every month.
  IMAGE_PATH = %r{[a-z0-9][a-z0-9.\-]*(?::\d+)?(?:/[a-z0-9][a-z0-9._\-]*)*}
  SOURCE_IMAGE = /\A#{IMAGE_PATH}(?::[\w][\w.\-]{0,127}(?:@sha256:\h{64})?|@sha256:\h{64})\z/

  # Named volumes only. A folder of the host would let an app's settings reach the
  # server's own files.
  VOLUME = %r{\A([a-z0-9][a-z0-9_\-]{0,40}):(/[\w.\-]+(?:/[\w.\-]+)*)\z}
  MEMORY = /\A[1-9]\d{0,6}[mg]\z/
  # Docker refuses less, after the build and with the old container already stopped.
  MIN_MEMORY_MB = 6

  CONTAINER_ONLY = %w[source_image volumes memory_limit cpu_limit pids_limit].freeze

  included do
    normalizes :source_image, with: ->(value) { value.to_s.strip.delete_prefix("docker://").presence }
    normalizes :memory_limit, with: ->(value) { value.to_s.strip.downcase.delete_suffix("b").presence }

    validates :source_image, format: { with: SOURCE_IMAGE, message: "must be an image with a tag or digest, such as ghcr.io/acme/shop:v1.2.0" },
              allow_blank: true
    validates :memory_limit, format: { with: MEMORY, message: "must be a number with m or g, such as 512m or 2g" }, allow_blank: true
    validates :cpu_limit, numericality: { greater_than_or_equal_to: 0.01, less_than: 1000 }, allow_nil: true
    validates :pids_limit, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
    validate :memory_limit_is_enough_for_docker
    validate :volumes_are_named_and_apart
    # On change only: a rule that arrives later must not stop an app from saving its status.
    validate :container_settings_are_for_docker,
             if: -> { will_save_change_to_deploy_method? || CONTAINER_ONLY.any? { |name| will_save_change_to_attribute?(name) } }
  end

  # "uploads:/uploads", as a list or as the form's lines.
  def volumes=(value)
    entries = value.is_a?(String) ? value.split(/[\n,]/) : Array(value)
    super(entries.map { |entry| entry.to_s.strip }.reject(&:blank?).uniq)
  end

  def volume_mounts
    volumes.filter_map { |entry| VOLUME.match(entry)&.captures }
  end

  # Under the app's stable key, so that two apps' "data" are two volumes and a rename
  # keeps the storage. `-vol-` keeps clear of the app's own database, `app-1-db-data`.
  def docker_volume_name(name) = "#{resource_key}-vol-#{name}"

  def container_flags
    flags = volume_mounts.map { |name, path| "-v #{Shellwords.escape("#{docker_volume_name(name)}:#{path}")}" }
    flags << "--memory #{Shellwords.escape(memory_limit)}" if memory_limit.present?
    flags << "--cpus #{cpu_limit.to_s("F")}" if cpu_limit
    flags << "--pids-limit #{pids_limit.to_i}" if pids_limit
    flags
  end

  # Docker checks the flags against the server it runs on (2 CPUs cannot give 4), and
  # says so only when the container is made. Asked here, before the old one is stopped.
  # nil when there is nothing to ask. `rm -v` takes unnamed volumes only.
  def container_flags_probe(image)
    return if container_flags.empty?

    %(cid=$(docker create #{container_flags.join(' ')} #{Shellwords.escape(image)}) && docker rm -v "$cid" >/dev/null)
  end

  # For a person to read.
  def container_limits
    [ memory_limit, ("#{cpu_limit.to_f.to_s.delete_suffix('.0')} CPU" if cpu_limit), ("#{pids_limit} processes" if pids_limit) ].compact
  end

  private

  def memory_limit_is_enough_for_docker
    return unless memory_limit.to_s.match?(MEMORY)
    return if memory_limit.end_with?("g") || memory_limit.to_i >= MIN_MEMORY_MB

    errors.add(:memory_limit, "must be at least #{MIN_MEMORY_MB}m")
  end

  def volumes_are_named_and_apart
    bad = volumes.reject { |entry| entry.match?(VOLUME) && entry.split("/").none? { |part| part.in?(%w[. ..]) } }
    if bad.any?
      errors.add(:volumes, "must each be a name and a path in the container, such as uploads:/uploads (got #{bad.first.inspect})")
    elsif volume_mounts.map(&:last).uniq.size < volumes.size
      errors.add(:volumes, "must each have a path of their own")
    end
  end

  def container_settings_are_for_docker
    return if docker?

    set = CONTAINER_ONLY.select { |name| public_send(name).present? }
    return if set.empty?

    errors.add(:base, "#{set.map { |name| name.humanize(capitalize: false) }.to_sentence} only #{set.one? ? 'applies' : 'apply'} to the docker deploy method")
  end
end
