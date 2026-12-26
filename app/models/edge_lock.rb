# One change at a time to where an app's traffic goes. A deploy, a rollback and
# DomainRoute all move the same route, from different processes, and each decides on
# what it saw before: a route job that looked before a deploy started would point the
# domain back at the container that deploy is about to remove.
#
# It is a lock of the database connection, not a row lock: it is held over SSH commands,
# and the app's record must stay writable meanwhile. It ends with its process.
module EdgeLock
  class Busy < StandardError; end

  NAMESPACE = 7_301
  # For what one change replaces on a whole server: Caddy's config. An app's lock may be
  # held while this one is asked for, never the other way round.
  SERVER_NAMESPACE = 7_302
  # For what an organization pays (Billing.lock): held over the calls to Stripe.
  BILLING_NAMESPACE = 7_303
  POLL = 0.5

  # wait: how long to try, in seconds. Raises Busy when it is still taken then.
  def self.hold(app, wait: 0, &) = take("#{NAMESPACE}, #{Integer(app.id)}", "the route of #{app.name}", wait, &)
  def self.hold_server(server, wait: 0, &) = take("#{SERVER_NAMESPACE}, #{server.id.to_i}", "the routes of #{server.name}", wait, &)
  def self.hold_billing(organization, wait: 0, &) = take("#{BILLING_NAMESPACE}, #{Integer(organization.id)}", "the plan of #{organization.name}", wait, &)

  def self.take(key, what, wait)
    App.with_connection do |db|
      deadline = now + wait
      until ask(db, "pg_try_advisory_lock(#{key})")
        raise Busy, "another change to #{what} is still running" if now >= deadline
        sleep POLL
      end
      begin
        yield
      ensure
        release(db, key)
      end
    end
  end

  # What was done under the lock is done. A connection that broke has given the lock
  # back already, and must not turn a finished cutover into a failed one.
  def self.release(db, key)
    ask(db, "pg_advisory_unlock(#{key})")
  rescue StandardError => e
    Rails.logger.warn("[EdgeLock] #{key} not released by hand: #{e.class}: #{e.message}")
  end

  # Jobs run with the query cache on, and it would answer the second time itself.
  def self.ask(db, call) = db.uncached { db.select_value("SELECT #{call}") }
  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  private_class_method :take, :release, :ask, :now
end
