# What a deploy does with the registry's answer to "who can read this image?".
#
# It runs INSIDE the deploy, at the two moments the answer can change anything:
#
#   before_push — the last point at which stopping keeps the source unpublished.
#   after_push  — the first point at which a repository this deploy CREATED can be
#                 seen at all. Before the push there was nothing to read; the
#                 registry chose its visibility on the push. By then the source
#                 is published or it is not, and stopping changes neither — so
#                 this one REPORTS (the log, the record on the app) and the next
#                 deploy's before_push is what refuses.
#
# It is not a preflight row because a preflight runs when a deploy is REQUESTED.
# Between the request and the push the destination can change (an env edit while
# the job is queued), some deploys are never requested that way at all (a
# transfer calls the deployer directly), and the trigger is a web request that a
# slow registry would hold open. The deploy worker is the one place every image
# passes through, at the moment it is about to leave.
#
# ONLY "public" refuses. Unpublished and unknown warn — a registry that is merely
# slow must not be able to stop the fleet shipping.
class ImageVisibilityGate
  # Set to true on an app whose image is MEANT to be readable (an open-source
  # distribution). It is the override for this gate, and deliberately not Force:
  # Force skips every preflight gate at once, so making it the way past this one
  # would teach people to skip the audit and seed gates to ship a public image.
  PUBLIC_ACK = "IMAGE_MAY_BE_PUBLIC".freeze

  Decision = Struct.new(:allowed, :level, :message, :result, keyword_init: true) do
    def allowed? = allowed
    def blocked? = !allowed
  end

  def self.declared_public?(app)
    app.env_hash[PUBLIC_ACK].to_s.strip.downcase.in?(%w[true 1 yes])
  end

  def initialize(app, prober:)
    @app = app
    @prober = prober
  end

  def before_push
    result = ask

    case result.status
    when :public
      return declared(result) if declared_public?

      refuse(result,
             "#{where(result)} is PUBLIC — #{result.detail}. Nothing was built or pushed. Make that " \
             "repository private, or set KAMAL_IMAGE_NAMESPACE to a private namespace, then deploy " \
             "again. If this image is meant to be public, set #{PUBLIC_ACK}=true on the app — Force " \
             "does not override this check. Rotate anything the image already exposed: it has been " \
             "readable for as long as it has been pushed.")
    when :private
      allow(result, :ok, "image visibility: #{result.detail}")
    when :unpublished
      allow(result, :warn, "image visibility: #{result.detail}. Conductor asks again once the push has landed.")
    else
      allow(result, :warn, "image visibility could not be verified: #{result.detail}")
    end
  end

  # Nil when there is nothing new to say: the verdict before the push was already
  # conclusive, or the registry still cannot be asked.
  def after_push(before)
    return nil unless before.result.unpublished? || before.result.unknown?

    result = ask

    case result.status
    when :public
      return declared(result) if declared_public?

      refuse(result, "#{published(before.result, result)} Make that repository private NOW and " \
                     "rotate anything in the image; to stop it recurring, set the namespace's default " \
                     "visibility to private or point KAMAL_IMAGE_NAMESPACE at one that is. If this " \
                     "image is meant to be public, set #{PUBLIC_ACK}=true on the app.")
    when :private
      allow(result, :ok, "image visibility after the push: #{result.detail}")
    when :unpublished
      allow(result, :warn, "image visibility after the push: #{result.detail}")
    end
  end

  private

  # An acknowledgement that cannot be read is not an acknowledgement. Whatever
  # goes wrong here, a public verdict stays a refusal.
  def declared_public?
    self.class.declared_public?(@app)
  rescue StandardError
    false
  end

  def ask = @prober.check.tap { |result| record(result) }

  # The record is for the app page. It is not part of the verdict, and a database
  # that cannot take a write must not be able to turn "private" into a failed
  # deploy — so a failure to record is logged and otherwise ignored.
  def record(result)
    @app.record_image_visibility!(result)
  rescue StandardError => e
    begin
      Rails.logger.warn("[image-visibility] could not record the verdict for app=#{@app.id} (#{e.class})")
    rescue StandardError
      nil # nothing about keeping a record may reach the verdict
    end
  end

  # Only claims what the two answers support. "Not readable before, readable
  # after" is this deploy's doing; "could not be asked before" is not known to be.
  def published(before, after)
    if before.unpublished?
      "THIS DEPLOY PUBLISHED #{where(after)} — #{after.detail}. It was not readable before the " \
        "push, so the registry created it public."
    else
      "#{where(after)} is PUBLIC — #{after.detail}. It could not be checked before the push, so " \
        "it may have been public all along; either way the image just pushed is readable."
    end
  end

  def where(result) = "#{result.repository} on #{result.registry}"

  # A published source is worth seeing on every deploy, so the declaration turns
  # the refusal into a warning and never into silence.
  def declared(result)
    allow(result, :warn,
          "#{where(result)} is PUBLIC, and #{PUBLIC_ACK} declares that deliberate — anyone can read " \
          "this image and the source inside it")
  end

  def allow(result, level, message)
    Decision.new(allowed: true, level: level, message: message, result: result)
  end

  def refuse(result, message)
    Decision.new(allowed: false, level: :fail, message: message, result: result)
  end
end
