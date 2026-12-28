require "test_helper"
require "socket"

class StorageCheckTest < ActiveSupport::TestCase
  setup { @org = Organization.create!(name: "Acme") }

  def connection(vendor, **attrs)
    @org.credentials.new({ name: "Storage", provider: "object_storage", storage_vendor: vendor, bucket_name: "acme-backups",
                           api_key: "AKIDEXAMPLE", api_secret: "secret/with+signs" }.merge(attrs))
  end

  # A bucket: answers like S3 does, from what is in it.
  class FakeBucket
    attr_reader :objects, :calls
    attr_accessor :refuse

    def initialize = (@objects = {}; @calls = []; @refuse = {})

    def call(verb, uri, headers, body, address)
      @calls << { verb: verb, uri: uri.dup, headers: headers, address: address }
      if (status, xml = refuse[verb == "GET" && uri.query ? "LIST" : verb])
        return StorageCheck::Response.new(status: status, body: xml)
      end

      case verb
      when "PUT" then objects[uri.path] = body
      when "DELETE" then objects.delete(uri.path)
      end
      found = uri.query ? objects.keys.map { |key| "<Key>#{key.split('/', 3).last}</Key>" }.join : objects[uri.path]
      StorageCheck::Response.new(status: 200, body: found)
    end
  end

  def check(connection, bucket, resolver: ->(_) { [ "93.184.216.34" ] })
    StorageCheck.new(connection, http: bucket.method(:call), resolver: resolver).call
  end

  test "it writes, reads, lists and deletes, and leaves nothing behind" do
    bucket = FakeBucket.new
    result = check(connection("wasabi", region: "eu-central-1"), bucket)

    assert result.ok?, result.message
    assert_equal %w[PUT GET GET DELETE], bucket.calls.pluck(:verb)
    assert_empty bucket.objects
    assert bucket.calls.none? { |call| call.to_s.include?("secret/with+signs") }, "the secret is never sent"
  end

  test "each service is asked at its own address, signed for its region" do
    { connection("wasabi", region: "ap-southeast-2") => [ "s3.ap-southeast-2.wasabisys.com", "ap-southeast-2" ],
      connection("aws_s3", region: "eu-west-1") => [ "s3.eu-west-1.amazonaws.com", "eu-west-1" ],
      connection("cloudflare_r2", account_id: "a" * 32) => [ "#{'a' * 32}.r2.cloudflarestorage.com", "auto" ],
      connection("cloudflare_r2", account_id: "a" * 32, jurisdiction: "eu") => [ "#{'a' * 32}.eu.r2.cloudflarestorage.com", "auto" ]
    }.each do |credential, (host, region)|
      assert credential.valid?, credential.errors.full_messages.to_sentence
      bucket = FakeBucket.new
      assert check(credential, bucket).ok?
      assert_equal host, bucket.calls.first[:uri].host
      assert_match %r{/#{region}/s3/aws4_request}, bucket.calls.first[:headers]["authorization"]
    end
  end

  test "keys that write but cannot list are refused, and the test file is removed" do
    bucket = FakeBucket.new
    bucket.refuse["LIST"] = [ 403, "<Error><Code>AccessDenied</Code></Error>" ]
    result = check(connection("wasabi", region: "us-east-1"), bucket)

    refute result.ok?
    assert_match(/may not list acme-backups/, result.message)
    assert_empty bucket.objects
  end

  test "the usual mistakes are named" do
    { "<Error><Code>NoSuchBucket</Code></Error>" => /no bucket named acme-backups/,
      "<Error><Code>SignatureDoesNotMatch</Code></Error>" => /secret key does not belong/,
      "<Error><Code>InvalidAccessKeyId</Code></Error>" => /does not know this access key/,
      "<Error><Code>AuthorizationHeaderMalformed</Code><Region>eu-west-1</Region></Error>" => /in the region eu-west-1, not us-east-1/,
      "<html>nonsense</html>" => /HTTP 400/ }.each do |xml, message|
      bucket = FakeBucket.new
      bucket.refuse["PUT"] = [ 400, xml ]
      assert_match message, check(connection("aws_s3", region: "us-east-1"), bucket).message
    end
  end

  test "a mistyped R2 account is a TLS error, and is named" do
    refused = ->(*) { raise OpenSSL::SSL::SSLError, "handshake failure" }
    assert_match(/account ID/, StorageCheck.new(connection("cloudflare_r2", account_id: "0" * 32), http: refused).call.message)
    assert_match(/Could not reach s3.us-east-1.wasabisys.com/, StorageCheck.new(connection("wasabi"), http: refused).call.message)
  end

  test "a customer's custom address cannot point Conductor at a private network" do
    @org.update!(signup_source: "customer")
    credential = connection("minio", endpoint: "https://storage.example.com", region: "us-east-1")
    bucket = FakeBucket.new
    result = check(credential, bucket, resolver: ->(_) { [ "93.184.216.34", "10.0.0.5" ] })
    refute result.ok?
    assert_empty bucket.calls

    assert check(credential, bucket).ok?
    assert_equal [ "93.184.216.34" ], bucket.calls.pluck(:address).uniq, "it dials the address that was checked"
  end

  test "over a real socket: no redirect is followed and a flood is cut off" do
    { "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/\r\nContent-Length: 0\r\n\r\n" => /HTTP 302/,
      "HTTP/1.1 200 OK\r\nContent-Length: 200000\r\n\r\n#{'x' * 200_000}" => /far more/ }.each do |answer, message|
      server = TCPServer.new("127.0.0.1", 0)
      thread = Thread.new do
        client = server.accept
        client.readpartial(4096)
        client.write(answer)
      rescue SystemCallError
        nil
      ensure
        client&.close
      end
      result = StorageCheck.new(connection("minio", endpoint: "http://127.0.0.1:#{server.addr[1]}", region: "us-east-1")).call
      refute result.ok?
      assert_match message, result.message
    ensure
      thread&.kill
      server&.close
    end
  end
end
