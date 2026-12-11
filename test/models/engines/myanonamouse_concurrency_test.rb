require "test_helper"

# Two real database connections, so the row lock and the stored-credential check in Connection#poll! run
# for real. Not transactional: each thread has its own connection and must see the other's commits, so
# the test deletes what it created.
class Engines::MyanonamouseConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  WAIT = 10

  test "a poll still out when the key is replaced on another connection drops its answer" do
    body = file_fixture("myanonamouse/json_load.json").read
    stats = stub_tracker({ "/jsonLoad.php" => [ 200, body, { "Set-Cookie" => "mam_id=from-old-request; path=/" } ] }) do
      sites(:myanonamouse).adapter.fetch("old-key")
    end

    connection = stub_tracker({ "/jsonLoad.php" => [ 200, body ] }) do
      Connection.connect!(user: users(:admin), site: sites(:myanonamouse), api_key: "old-key")
    end
    in_flight = Queue.new
    release = Queue.new
    poller = replacer = nil

    poller = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        polling = Connection.find(connection.id)
        adapter = Object.new
        adapter.define_singleton_method(:fetch) do |*, **|
          in_flight << true
          release.pop
          stats
        end
        polling.site.define_singleton_method(:adapter) { adapter }
        polling.poll!
      end
    end
    assert_not_nil in_flight.pop(timeout: WAIT), "the poll never reached the tracker"

    replacer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        stub_tracker({ "/jsonLoad.php" => [ 200, body ] }) { Connection.find(connection.id).replace_key!("newer-key") }
      end
    end
    assert replacer.join(WAIT), "replace_key! did not finish (deadlock?)"
    replacer.value

    release << true
    assert poller.join(WAIT), "poll! did not finish (deadlock?)"
    assert_nil poller.value

    connection.reload
    assert_equal "newer-key", connection.credential
    assert connection.ok?
    assert_equal 0, connection.failure_count
    assert_equal 2, connection.snapshots.count, "the connect snapshot and the replacement's, not the stale poll's"
  ensure
    # Stop both threads before touching anything they use. Unblock the poller, give each a bounded time,
    # and kill a stuck one (its ensure blocks run, so stub_tracker puts Engines::Http.get back) before
    # the rows go and the next test starts.
    release&.close
    [ poller, replacer ].compact.each do |thread|
      next if thread.join(WAIT)

      thread.kill
      thread.join(WAIT)
    rescue StandardError
      # join raises what the thread died of. The test reports that, if it got that far; this only needs the
      # thread stopped, and the rows below deleted whatever happened.
    end
    if connection
      Snapshot.where(connection_id: connection.id).delete_all
      Connection.where(id: connection.id).delete_all
    end
  end

  test "a replacement waits for a switch to the user script that is still committing, then stores nothing" do
    site = sites(:myanonamouse)
    original = site.attributes.slice("key_owner", "availability", "instance_credential")
    Site.where(id: site.id).update_all(availability: "everyone")
    body = file_fixture("myanonamouse/json_load.json").read
    stats = stub_tracker({ "/jsonLoad.php" => [ 200, body ] }) { site.adapter.fetch("any-key") }
    # A connection without a key (a member whose key went), so the switch has no row of theirs to lock.
    connection = users(:alice).connections.create!(site:, external_user_id: "98765", external_username: "mouseuser", status: :needs_key)
    switch_paused = Queue.new
    release_switch = Queue.new
    reaching_lock = Queue.new
    switcher = replacer = nil

    switcher = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        switching = Site.find(site.id)
        # The switch has done its work and holds the site's lock, but hasn't committed.
        switching.define_singleton_method(:update!) do |*args, **options|
          switch_paused << true
          release_switch.pop
          super(*args, **options)
        end
        switching.use_user_script!(keep: nil)
      end
    end
    assert_not_nil switch_paused.pop(timeout: WAIT), "the switch never got to its last step"

    replacer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        replacing = Connection.find(connection.id)
        adapter = Object.new
        adapter.define_singleton_method(:fetch) { |*, **| stats }
        replacing.site.define_singleton_method(:adapter) { adapter }
        # Says when the replacement is about to ask for the site's lock, which the open switch holds.
        replacing.site.define_singleton_method(:lock!) do |*args|
          reaching_lock << true
          super(*args)
        end
        begin
          replacing.replace_key!("new-mam-id")
          nil
        rescue Engines::Error => error
          error
        end
      end
    end
    assert_not_nil reaching_lock.pop(timeout: WAIT), "the replacement never reached the site's lock"
    assert_nil replacer.join(0.5), "replace_key! must wait for the site's lock while the switch is open"

    release_switch << true
    assert switcher.join(WAIT), "the switch did not finish (deadlock?)"
    switcher.value
    assert replacer.join(WAIT), "replace_key! did not finish (deadlock?)"
    assert_kind_of Engines::Error, replacer.value, "refused once the tracker is on the user script"

    assert Site.find(site.id).user_script_key?
    assert_nil connection.reload.credential, "no mam_id stored under the user script"
    assert_empty connection.snapshots
  ensure
    release_switch&.close
    [ switcher, replacer ].compact.each do |thread|
      next if thread.join(WAIT)

      thread.kill
      thread.join(WAIT)
    rescue StandardError
      # Only needs the thread stopped; the test reports what it died of.
    end
    Site.where(id: site.id).update_all(original) if original
    if connection
      Snapshot.where(connection_id: connection.id).delete_all
      Connection.where(id: connection.id).delete_all
    end
  end
end
