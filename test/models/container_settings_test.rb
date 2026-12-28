require "test_helper"

class ContainerSettingsTest < ActiveSupport::TestCase
  setup do
    @org = Organization.create!(name: "Acme")
    @app = @org.apps.create!(name: "Shop", deploy_method: "docker", repository_url: "https://github.com/x/y.git")
  end

  def assert_accepts(attribute, *values)
    values.each { |value| @app.public_send("#{attribute}=", value); assert @app.valid?, "#{value.inspect}: #{@app.errors.full_messages}" }
  end

  def assert_refuses(attribute, *values)
    values.each { |value| @app.public_send("#{attribute}=", value); assert @app.invalid?, "#{attribute} took #{value.inspect}" }
  end

  test "an image needs a tag or a digest, and nothing a shell would read" do
    digest = "sha256:#{'0a' * 32}"
    assert_accepts :source_image, "postgres:17", "ghcr.io/acme/shop:v1.2.0", "registry.example.com:5000/a/b_c:1", "acme/shop@#{digest}",
                   "acme/shop:v1@#{digest}", " docker://acme/shop:v1 ", "", nil
    assert_refuses :source_image, "acme/shop", "registry.example.com:5000/shop", "-v:1", "--privileged:1", "a:b c", "a:$(id)", "a:b;id",
                   "a:b\nc", "Acme/Shop:1", "acme/shop@sha256:12", "a/../b:1 "
  end

  test "storage is a named volume and a folder in the container" do
    assert_accepts :volumes, [ "uploads:/uploads" ], "uploads:/uploads\n db_1:/var/lib/data \n\n", [], "", nil
    @app.volumes = "a:/a\r\nb:/b\r\n"
    assert_equal [ "a:/a", "b:/b" ], @app.volumes
    assert_refuses :volumes, [ "/etc:/etc" ], [ "/var/run/docker.sock:/var/run/docker.sock" ], [ "../x:/x" ], [ "x:/" ], [ "x:relative" ],
                   [ "x:/a:ro" ], [ "x:/a/../../etc" ], [ "x:/a b" ], [ "x:/$(id)" ], [ "x:/same", "y:/same" ], [ 5 ], [ { "a" => 1 } ]
  end

  test "limits" do
    assert_accepts :memory_limit, "512m", "2g", "2GB", " 1G ", "", nil
    assert_equal "1g", @app.tap { |app| app.memory_limit = " 1Gb " }.memory_limit
    assert_refuses :memory_limit, "512", "0m", "5m", "1.5g", "2t", "lots", "2g --privileged"
    @app.memory_limit = nil
    assert_accepts :cpu_limit, 0.5, "2", nil, ""
    assert_refuses :cpu_limit, 0, -1, 1000, "many"
    @app.cpu_limit = nil
    assert_accepts :pids_limit, 1, "512", nil, ""
    assert_refuses :pids_limit, 0, -1, 1.5, "x"
  end

  # Kamal and native deploys would drop them without a word.
  test "they are refused where they would be ignored" do
    @app.update!(volumes: [ "uploads:/uploads" ])
    @app.deploy_method = "native"
    assert @app.invalid?
    assert_match(/volumes only applies to the docker deploy method/, @app.errors.full_messages.to_sentence)

    native = @org.apps.create!(name: "Old", deploy_method: "native")
    native.update_columns(memory_limit: "1g")
    assert native.reload.update(status: "running"), "a status change is not held up by a setting nobody touched"
  end

  test "a name another organization uses gets a slug of its own; one in use here is refused with the app that has it" do
    server = @org.servers.create!(name: "box", status: "online", ip_address: "10.0.0.1")
    @app.update!(server: server)
    refute @org.apps.build(name: "Shop", deploy_method: "docker").valid?, "a create sent twice does not make two apps"
    second = Organization.create!(name: "Next").apps.create!(name: "Shop", deploy_method: "docker")
    assert_equal [ "shop-2", "conductor/shop-2" ], [ second.slug, second.image_name ]

    mine = @org.apps.build(name: "X", slug: "shop", deploy_method: "docker")
    assert mine.invalid?
    assert_equal [ "Slug has already been taken by the app Shop on box" ], mine.errors.full_messages

    theirs = Organization.create!(name: "Other").apps.build(name: "X", slug: "shop", deploy_method: "docker")
    assert theirs.invalid?
    assert_equal [ "Slug has already been taken" ], theirs.errors.full_messages, "another organization's app is not named"
  end
end
