require "test_helper"

class AppSecretMaskTest < ActiveSupport::TestCase
  def mask(text, *secrets, cut: false) = AppSecretMask.new(secrets).mask(text, cut: cut)

  test "replaces every occurrence of a stored secret" do
    assert_equal "a [HIDDEN] b [HIDDEN]", mask("a hunter22 b hunter22", "hunter22")
  end

  test "leaves text alone when there is nothing to hide" do
    assert_equal "plain", mask("plain", "hunter22")
    assert_equal "plain", mask("plain")
  end

  test "hides all of two secrets that overlap" do
    assert_equal "[HIDDEN]", mask("abcdefghij", "abcdef", "efghij")
  end

  test "hides all of a secret that overlaps with itself" do
    assert_equal "[HIDDEN]", mask("ababab", "abab")
  end

  test "hides the longer secret whole when a shorter one is part of it" do
    assert_equal "x [HIDDEN] y", mask("x hunter22-long y", "hunter22", "hunter22-long")
  end

  test "hides the start of a secret that the cut split, whatever length is left" do
    secret = "s3cr3t-value"
    (1...secret.length).each do |kept|
      assert_equal "log: [HIDDEN]", mask("log: #{secret.first(kept)}", secret, cut: true), "#{kept} characters were left"
    end
  end

  test "finds the longest start of a secret at a cut, also when the secret repeats itself" do
    random = Random.new(1)
    some = ->(most) { Array.new(random.rand(4..most)) { %w[a b].sample(random: random) }.join }

    300.times do
      secrets, text = [ some.(9), some.(9) ], some.(12)
      left = secrets.flat_map { |secret| (1...secret.size).select { |size| text.end_with?(secret.first(size)) } }.max.to_i
      # Whole secrets are another test's matter.
      next if secrets.any? { |secret| text.include?(secret) }

      assert_equal text.first(text.size - left) + ("[HIDDEN]" if left.positive?).to_s, mask(text, *secrets, cut: true), [ text, secrets ].inspect
    end
  end

  test "does not touch the end of output that was not cut" do
    assert_equal "log: s", mask("log: s", "s3cr3t-value")
  end

  test "works on bytes, so a secret with other scripts in it is hidden after a cut inside a character" do
    secret = "pässwörd"
    cut = secret.b.byteslice(0, 2) # "p" and half of "ä"

    assert_equal "[HIDDEN]", mask(cut, secret, cut: true)
    assert_equal "ok [HIDDEN]", mask("ok #{secret}".b, secret)
  end

  test "a value too short to tell from ordinary text is left alone" do
    assert_equal "exit 1", mask("exit 1", "1")
    assert_equal "abc [HIDDEN]", mask("abc abcd", "abc", "abcd")
  end

  test "hides a secret that was saved with a line break or space at its end" do
    [ "my-api-token\n", "my-api-token\r\n", " my-api-token " ].each do |saved|
      assert_equal "token=[HIDDEN] done", mask("token=my-api-token done", saved), saved.inspect
    end
  end

  test "hides a long secret whose line breaks were saved the way a browser sends them" do
    assert_equal "[HIDDEN]", mask("first-line\nsecond-line", "first-line\r\nsecond-line")
    assert_equal "[HIDDEN]", mask("first-line\nsec", "first-line\r\nsecond-line", cut: true)
  end

  test "hides a secret as JSON prints it" do
    assert_equal '{"a":"[HIDDEN]"}', mask({ a: 'pa"ss&word' }.to_json, 'pa"ss&word')
    assert_equal '{"a":"[HIDDEN]"}', mask(JSON.generate(a: 'pa"ss&word'), 'pa"ss&word')
  end

  test "a line keeps the spaces at its ends when it is hidden" do
    assert_equal "x [HIDDEN]", mask("x abcdefghijklmn  ", "first\nabcdefghijklmn  ")
  end

  test "a secret that is not valid text is hidden and breaks nothing" do
    assert_equal "a [HIDDEN]", mask("a pa\xFFss".b, "pa\xFFss")
  end

  test "a short line of a long secret is not hidden on its own" do
    assert_equal "a short-line", mask("a short-line", "0123456789abcdefghij\nshort-line")
  end

  test "a command keeps its parts when a secret is spread over several of them" do
    mask = AppSecretMask.new([ "correct horse", "hunter22" ])

    assert_equal [ "unlock", "--with=[HIDDEN]", "[HIDDEN]!", "now" ], mask.mask_parts([ "unlock", "--with=correct", "horse!", "now" ])
    assert_equal [ "a b", "[HIDDEN]", "" ], mask.mask_parts([ "a b", "hunter22", "" ])
    assert_equal [ "é", "[HIDDEN]" ], mask.mask_parts([ "é", "hunter22" ])
  end

  class StoredSecrets < ActiveSupport::TestCase
    setup do
      @org = Organization.create!(name: "Acme")
      @app = @org.apps.create!(name: "shop", repository_url: "https://example.com/shop.git", deploy_method: "docker")
    end

    def masked(text) = AppSecretMask.for(@app.reload).mask(text)

    test "knows the app's secret settings, migration-only ones included" do
      @app.env_variables.create!(key: "API_TOKEN", value: "runtime-secret", secret: true)
      @app.migration_env_variables.create!(key: "OWNER_LOGIN", value: "migration-secret")

      assert_equal "[HIDDEN] [HIDDEN]", masked("runtime-secret migration-secret")
    end

    test "leaves an ordinary setting readable" do
      @app.env_variables.create!(key: "LOG_LEVEL", value: "verbose-mode", secret: false)

      assert_equal "verbose-mode", masked("verbose-mode")
    end

    test "hides a setting whose name says secret, even when nobody ticked the box" do
      @app.env_variables.create!(key: "SMTP_PASSWORD", value: "unticked-value", secret: false)

      assert_equal "[HIDDEN]", masked("unticked-value")
    end

    test "hides the password inside an address on its own, encoded or not" do
      @app.env_variables.create!(key: "QUEUE", value: "amqp://shop:p%40ssword1@queue:5672/", secret: false)

      assert_equal "amqp://shop:[HIDDEN]@queue:5672/", masked("amqp://shop:p%40ssword1@queue:5672/")
      assert_equal "[HIDDEN]", masked("p@ssword1")
    end

    test "hides the password inside a secret address on its own" do
      @app.env_variables.create!(key: "DATABASE_URL", value: "postgres://u:my-db-pass@db/app", secret: true)

      assert_equal "failed: [HIDDEN]", masked("failed: my-db-pass")
    end

    test "hides settings that other logs treat as secret, but not an everyday value" do
      { "BASIC_AUTH" => "admin-login", "WEBHOOK_SIGNATURE" => "sig-value", "PASSWORD_SALT" => "salt-value" }.each { |key, value| @app.env_variables.create!(key: key, value: value, secret: false) }
      @app.env_variables.create!(key: "AUTH_ENABLED", value: "true", secret: false)
      @app.env_variables.create!(key: "SMTP_PASSWORD", value: "48213", secret: false)

      @app.env_variables.create!(key: "TOKEN_TTL", value: "3600", secret: false)

      assert_equal "[HIDDEN] [HIDDEN] [HIDDEN] [HIDDEN] true 3600", masked("admin-login sig-value salt-value 48213 true 3600")
    end

    test "hides a password that is an everyday word" do
      { "DB_PASSWORD" => "none", "API_TOKEN" => "null", "APP_SECRET" => "true" }.each { |key, value| @app.env_variables.create!(key: key, value: value, secret: false) }

      assert_equal "[HIDDEN] [HIDDEN] [HIDDEN]", masked("none null true")
    end

    test "a switch is not taken for the secret that its name ends with" do
      %w[AUTH_BYPASS VERIFY_SIGNATURE CORS_ALLOW_CREDENTIALS REQUIRE_TOKEN].each { |key| @app.env_variables.create!(key: key, value: "false", secret: false) }

      assert_equal "false", masked("false")
    end

    test "knows the app's webhook secret and deploy key" do
      key = valid_private_key
      @app.create_deploy_key!(private_key: key, public_key: "ssh-rsa AAAA")

      assert_equal "[HIDDEN]", masked(@app.webhook_secret)
      assert_equal "[HIDDEN]", masked(key.lines[1].chomp)
    end

    test "an address whose password decodes to broken text does not stop every command" do
      @app.env_variables.create!(key: "QUEUE", value: "amqp://u:pass%FFword@queue/", secret: false)

      assert_equal "[HIDDEN] [HIDDEN]", masked("pass%FFword pass\xFFword".b)
    end

    test "the rest of an address stays readable when its query has an address in it" do
      url = "postgres://u:plain-pass@db.internal:5432/app?note=a@b.example"
      @app.env_variables.create!(key: "ADDRESS", value: url, secret: false)

      assert_equal url.sub("plain-pass", "[HIDDEN]"), masked(url)
    end

    test "hides a password in an address that should have been encoded and was not" do
      { "redis+tls://default:p?ss/w#rd@redis:6379/0" => "p?ss/w#rd", "postgres://u:plain-pass@db/app?note=a@b" => "plain-pass",
        "postgres://app:abc+def%21@db:5432/prod" => "abc+def!", "postgres://u:two words@db/app" => "two words",
        "postgres://u:with@sign@db/app" => "with@sign", "postgres://u:p@ss/word@db/app" => "p@ss/word",
        "redis://default:my@pass#1@redis:6379/0" => "my@pass#1", "postgres://u:a@b/c?d@db/app?note=x@y" => "a@b/c?d", "postgres://u:sl/ash@db/app?mail=a@b.example" => "sl/ash", "postgres://db/app?user=u&password=in-query" => "in-query",
        "host=db user=u password=in-dsn dbname=app" => "in-dsn" }.each do |url, password|
        @app.env_variables.destroy_all
        @app.env_variables.create!(key: "ADDRESS", value: url, secret: false)
        assert_equal "[HIDDEN]", masked(password), url
      end
    end

    test "knows the password of a database Conductor made, even when the app was given another address" do
      server = @org.servers.create!(name: "s", status: "online", ip_address: "10.0.0.1")
      cluster = @org.database_clusters.create!(name: "c", server: server, container_name: "pg", admin_username: "conductor")
      cluster.databases.create!(organization: @org, app: @app, name: "shop_production", username: "shop", password: "made-by-conductor", status: "active")
      @app.env_variables.create!(key: "DATABASE_URL", value: "postgres://elsewhere/db", secret: true)

      assert_equal "[HIDDEN]", masked("made-by-conductor")
    end

    test "knows the database address that Conductor makes at deploy" do
      url = "postgres://shop:derived-pass@app-db:5432/shop"
      @app.stub(:derived_database_urls, { "DATABASE_URL" => url }) do
        assert_equal "[HIDDEN] [HIDDEN]", AppSecretMask.for(@app).mask("#{url} derived-pass")
      end
    end

    test "knows the registry password that the app has from its organization" do
      @app.stub(:inherited_registry_pairs, [ [ "KAMAL_REGISTRY_PASSWORD", "registry-pass" ] ]) do
        assert_equal "[HIDDEN]", AppSecretMask.for(@app).mask("registry-pass")
      end
    end

    test "hides a secret of several lines when they come back one by one" do
      key = "-----BEGIN KEY-----\nabcdefghijklmnopqrstuvwxyz\n0123456789abcdefghijklmnop\n-----END KEY-----"
      @app.env_variables.create!(key: "SIGNING", value: key, secret: true)

      assert_equal "[HIDDEN]", masked(key)
      assert_equal "line: [HIDDEN]", masked("line: 0123456789abcdefghijklmnop")
      assert_equal "[HIDDEN]", masked(key.gsub("\n", '\n'))
    end
  end
end
