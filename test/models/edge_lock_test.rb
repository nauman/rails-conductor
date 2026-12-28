require "test_helper"

class EdgeLockTest < ActiveSupport::TestCase
  setup do
    org = Organization.create_for(User.create!(email: "edge-lock@example.com"), name: "Acme")
    @app = org.apps.create!(name: "shop")
  end

  # Another process: a lock belongs to a database session, and a test has only one.
  def elsewhere
    session = PG.connect(App.connection.raw_connection.conninfo_hash.compact)
    yield ->(call) { session.exec("SELECT #{call}(#{EdgeLock::NAMESPACE}, #{@app.id})").getvalue(0, 0) == "t" }
  ensure
    session&.close
  end

  test "it keeps other processes out while it is held, and only then" do
    elsewhere do |ask|
      assert_equal :done, EdgeLock.hold(@app) { assert_not ask.("pg_try_advisory_lock"); :done }
      assert ask.("pg_try_advisory_lock")
    end
  end

  test "the lock of a server is another one than that of an app, and can be taken inside it" do
    server = Server.new(id: @app.id, name: "box")
    elsewhere do |ask|
      EdgeLock.hold(@app) do
        EdgeLock.hold_server(server) { nil }
        assert_not ask.("pg_try_advisory_lock"), "the app's lock is still held"
      end
      ask.("pg_try_advisory_lock")
      assert_equal :mine, EdgeLock.hold_server(server) { :mine }
    end
  end

  test "a held lock is refused at once, or waited for" do
    elsewhere do |ask|
      ask.("pg_try_advisory_lock")
      assert_raises(EdgeLock::Busy) { EdgeLock.hold(@app) { flunk } }
      assert_raises(EdgeLock::Busy) { EdgeLock.hold(@app, wait: 0.6) { flunk } }

      # With the query cache on, as in a job: the first answer must not be the last.
      App.cache do
        freed = false
        EdgeLock.stub(:sleep, ->(_) { freed ||= ask.("pg_advisory_unlock") }) do
          assert_equal :mine, EdgeLock.hold(@app, wait: 5) { :mine }
        end
        assert ask.("pg_try_advisory_lock"), "released for real too"
      end
    end
  end

  test "it is given back after an error, and giving it back never raises" do
    elsewhere do |ask|
      assert_raises(ArgumentError) { EdgeLock.hold(@app) { raise ArgumentError } }
      assert ask.("pg_try_advisory_lock")
      ask.("pg_advisory_unlock")
    end
    broken = Object.new
    def broken.uncached = raise(ActiveRecord::ConnectionFailed, "gone")
    assert_nothing_raised { EdgeLock.send(:release, broken, "1, 1") }
  end
end
