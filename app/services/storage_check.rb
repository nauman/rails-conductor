require "net/http"
require "aws-sigv4"

# Does this storage connection work? Asked by doing what a backup does with it: write a
# small file, read it back, list it, delete it. "The keys were accepted" is not enough:
# keys that can write and not list fail at the end of the first backup.
#
# It runs from Conductor, on addresses a customer may have typed, so an org the operator
# did not vet is held to public addresses (EgressGuard), the socket goes to the address
# that was checked, and redirects are not followed. The secret signs the requests and is
# never sent.
class StorageCheck
  Result = Struct.new(:ok, :message, keyword_init: true) { def ok? = ok }
  Response = Struct.new(:status, :body, keyword_init: true) do
    def ok? = status.between?(200, 299)
    def code = body.to_s[%r{<Code>([A-Za-z0-9]+)</Code>}, 1]
    def region = body.to_s[%r{<Region>([a-z0-9-]+)</Region>}, 1]
  end
  class Failed < StandardError; end

  PREFIX = "conductor-connection-test".freeze
  MAX_BODY = 64.kilobytes

  def initialize(credential, http: nil, resolver: EgressGuard.method(:system_resolve))
    @credential = credential
    @vendor = BackupVendors[credential.storage_vendor]
    @http = http || method(:perform)
    @resolver = resolver
  end

  def call
    key = "#{PREFIX}/#{SecureRandom.hex(8)}.txt"
    content = "Conductor wrote this to test the connection. It is safe to delete."
    written = false

    step("write to", "PUT", key, body: content)
    written = true
    read = step("read from", "GET", key)
    raise Failed, "The test file came back different from what was written." unless read.body.to_s == content
    listed = step("list", "GET", nil, query: { "list-type" => "2", "prefix" => key })
    raise Failed, "The test file was written, but the bucket does not list it." unless listed.body.to_s.include?(key)
    step("delete from", "DELETE", key)
    written = false

    Result.new(ok: true, message: "Conductor wrote, read, listed and deleted a test file in #{@credential.bucket_name}.")
  rescue Failed, EgressGuard::Refused => e
    Result.new(ok: false, message: e.message)
  rescue SocketError, SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError => e
    Result.new(ok: false, message: unreachable(e))
  ensure
    remove(key) if written
  end

  private

  def step(action, verb, key, query: {}, body: nil)
    response = request(verb, key, query: query, body: body)
    return response if response.ok?

    raise Failed, explain(action, response)
  end

  def remove(key)
    request("DELETE", key)
  rescue StandardError => e
    Rails.logger.warn("[StorageCheck] left #{key} behind: #{e.class}")
  end

  def explain(action, response)
    bucket = @credential.bucket_name
    case response.code
    when "InvalidAccessKeyId", "Unauthorized"
      "#{@vendor.label} does not know this access key ID.#{r2_hint}"
    when "SignatureDoesNotMatch"
      "The secret key does not belong to this access key ID. Paste it again."
    when "NoSuchBucket"
      "There is no bucket named #{bucket} here. Create it at #{@vendor.label} first, or check the name and #{place}."
    when "PermanentRedirect", "AuthorizationHeaderMalformed", "IllegalLocationConstraintException", "TemporaryRedirect"
      "The bucket #{bucket} is in #{response.region ? "the region #{response.region}" : 'another region'}, not #{@vendor.region(@credential)}."
    when "AccessDenied", "AllAccessDisabled"
      "These keys may not #{action} #{bucket}. They need to read, write, list and delete objects in it."
    else
      "#{@vendor.label} refused to #{action} #{bucket}: #{response.code || "HTTP #{response.status}"}."
    end
  end

  # An R2 address holds the account ID, and Cloudflare has no certificate for one it does
  # not know, so a mistyped ID is a TLS error.
  def unreachable(error)
    if @vendor.key == "cloudflare_r2" && error.is_a?(OpenSSL::SSL::SSLError)
      return "Cloudflare R2 does not answer for this account ID and jurisdiction. Check both on the R2 overview page."
    end

    "Could not reach #{endpoint.host}: #{error.message.truncate(120)}"
  end

  def r2_hint
    return unless @vendor.key == "cloudflare_r2"

    " Cloudflare shows a token value and, below it, an Access Key ID with a Secret Access Key: use the lower pair."
  end

  def place = @vendor.key == "cloudflare_r2" ? "the account and jurisdiction" : "the region"

  def endpoint = @endpoint ||= URI(@vendor.api_url(@credential))

  # Path-style (/bucket/key) works at every vendor here, and for bucket names with dots.
  def request(verb, key, query: {}, body: nil)
    uri = endpoint.dup
    uri.path = [ "", @credential.bucket_name, key ].compact.join("/")
    uri.query = URI.encode_www_form(query) if query.any?
    signed = signer.sign_request(http_method: verb, url: uri.to_s, body: body.to_s)
    @http.call(verb, uri, signed.headers, body, address)
  end

  def address
    organization = @credential.organization
    return unless organization&.untrusted_network_origin?

    @address ||= EgressGuard.resolve!(endpoint.host, organization: organization, resolver: @resolver)
  end

  def signer
    @signer ||= Aws::Sigv4::Signer.new(
      service: "s3", region: @vendor.region(@credential), uri_escape_path: false,
      access_key_id: @credential.api_key, secret_access_key: @credential.api_secret
    )
  end

  def perform(verb, uri, headers, body, address)
    request = Net::HTTP.const_get(verb.capitalize).new(uri)
    headers.each { |name, value| request[name] = value }
    request["Accept-Encoding"] = "identity"
    request.body = body if body
    http = address ? Net::HTTP.new(uri.hostname, uri.port, nil) : Net::HTTP.new(uri.hostname, uri.port)
    http.ipaddr = address if address
    http.use_ssl = uri.scheme == "https"
    http.open_timeout = 5
    http.read_timeout = 10
    http.max_retries = 0
    http.start do |connection|
      connection.request(request) do |response|
        received = +""
        response.read_body do |chunk|
          received << chunk
          raise Failed, "#{uri.host} answered with far more than a storage service would." if received.bytesize > MAX_BODY
        end
        return Response.new(status: response.code.to_i, body: received.force_encoding("UTF-8").scrub)
      end
    end
  end
end
