require "test_helper"

class Engines::MyanonamouseTest < ActiveSupport::TestCase
  MAM_ID = "abc123%2Fdef%3D"

  test "stats come from /jsonLoad.php?snatch_summary with the mam_id cookie" do
    stub_tracker({ "/jsonLoad.php" => tracker_file("myanonamouse", "json_load") }) do |requests|
      stats = sites(:myanonamouse).adapter.fetch(MAM_ID)

      assert_equal "98765", stats.external_user_id
      assert_equal "mouseuser", stats.external_username
      assert_equal 53_883_523_816_356, stats.uploaded
      assert_equal 191_885, stats.downloaded
      assert_equal BigDecimal("280811547.6267"), stats.ratio
      assert_equal BigDecimal("33425"), stats.bonus_points
      assert_equal 691, stats.seeding
      assert_equal 3, stats.leeching
      assert_equal 730, stats.snatched
      assert_equal 3, stats.hit_and_runs
      assert_equal 10, stats.uploads
      assert_equal "VIP", stats.user_class
      assert_nil stats.rotated_credential

      assert_equal "https://www.myanonamouse.net/jsonLoad.php?snatch_summary", requests.first[:uri].to_s
      assert_equal "mam_id=#{MAM_ID}", requests.first[:headers]["Cookie"]
    end
  end

  test "extract_mam_id accepts a bare value, a mam_id= pair, or a full Cookie header" do
    assert_equal MAM_ID, Engines::Myanonamouse.extract_mam_id("  #{MAM_ID}  ")
    assert_equal MAM_ID, Engines::Myanonamouse.extract_mam_id("mam_id=#{MAM_ID}")
    assert_equal MAM_ID, Engines::Myanonamouse.extract_mam_id("uid=98765; mam_id=#{MAM_ID}; path=/")
    assert_equal MAM_ID, sites(:myanonamouse).credential_from(api_key: "uid=98765; mam_id=#{MAM_ID}")
  end

  test "a rotated mam_id in Set-Cookie is returned and persisted on connect, poll, and replace_key" do
    body = file_fixture("myanonamouse/json_load.json").read
    rotated = "rotated987%2Fxyz%3D"
    headers = { "Set-Cookie" => [ "other=1; Path=/", "mam_id=#{rotated}; expires=Thu, 01-Jan-2027 00:00:00 GMT; path=/; secure; HttpOnly" ] }

    stub_tracker({ "/jsonLoad.php" => [ 200, body, headers ] }) do
      connection = Connection.connect!(user: users(:admin), site: sites(:myanonamouse), api_key: MAM_ID)
      assert_equal rotated, connection.reload.credential

      rotated_again = "rotated654%2Fuvw%3D"
      stub_tracker({ "/jsonLoad.php" => [ 200, body, { "Set-Cookie" => "mam_id=#{rotated_again}; path=/" } ] }) do |requests|
        assert connection.poll!
        assert_equal "mam_id=#{rotated}", requests.first[:headers]["Cookie"]
        assert_equal rotated_again, connection.reload.credential
      end

      replaced_rotated = "replaced321%2Fabc%3D"
      stub_tracker({ "/jsonLoad.php" => [ 200, body, { "Set-Cookie" => "mam_id=#{replaced_rotated}; path=/" } ] }) do
        connection.replace_key!("fresh-manual-cookie")
        assert_equal replaced_rotated, connection.reload.credential
      end
    end
  end

  test "an unchanged or deleted Set-Cookie does not overwrite the stored credential" do
    body = file_fixture("myanonamouse/json_load.json").read

    stub_tracker({ "/jsonLoad.php" => [ 200, body, { "Set-Cookie" => "mam_id=#{MAM_ID}; path=/" } ] }) do
      assert_nil sites(:myanonamouse).adapter.fetch(MAM_ID).rotated_credential
    end

    stub_tracker({ "/jsonLoad.php" => [ 200, body, { "Set-Cookie" => "mam_id=deleted; path=/" } ] }) do
      assert_nil sites(:myanonamouse).adapter.fetch(MAM_ID).rotated_credential
    end
  end

  test "zero downloaded bytes leaves ratio nil and missing snatch_summary leaves counts nil" do
    payload = JSON.parse(file_fixture("myanonamouse/json_load.json").read).merge("downloaded_bytes" => 0, "ratio" => "---")
    payload.delete("snatch_summary")
    stub_tracker({ "/jsonLoad.php" => [ 200, payload.to_json ] }) do
      stats = sites(:myanonamouse).adapter.fetch(MAM_ID)
      assert_nil stats.ratio
      assert_nil stats.seeding
      assert_nil stats.leeching
      assert_nil stats.snatched
      assert_nil stats.hit_and_runs
      assert_nil stats.uploads
    end
  end

  test "refused, redirected, or signed-out cookies ask for a new one and never echo the cookie" do
    assert_raises(Engines::AccessDenied) { sites(:myanonamouse).adapter.fetch("   ") }

    stub_tracker({ "/jsonLoad.php" => [ 403, "" ] }) do
      assert_raises(Engines::AccessDenied) { sites(:myanonamouse).adapter.fetch(MAM_ID) }
    end

    stub_tracker({ "/jsonLoad.php" => [ 302, "", { "Location" => "https://www.myanonamouse.net/login.php" } ] }) do
      assert_raises(Engines::AccessDenied) { sites(:myanonamouse).adapter.fetch(MAM_ID) }
    end

    stub_tracker({ "/jsonLoad.php" => [ 200, { "Error" => "Error, you are not signed in (#{MAM_ID})" }.to_json ] }) do
      error = assert_raises(Engines::AccessDenied) { sites(:myanonamouse).adapter.fetch(MAM_ID) }
      assert_match "aren't signed in", error.message
      assert_no_match(/#{Regexp.escape(MAM_ID)}|not signed in/, error.message, "what the tracker wrote isn't repeated")
    end

    stub_tracker({ "/jsonLoad.php" => [ 200, { "Error" => "Temporary outage for #{MAM_ID}" }.to_json ] }) do
      error = assert_raises(Engines::Error) { sites(:myanonamouse).adapter.fetch(MAM_ID) }
      assert_not_kind_of Engines::AccessDenied, error
      assert_equal "MyAnonamouse answered with an error Sherlock doesn't understand.", error.message
    end

    stub_tracker({ "/jsonLoad.php" => [ 429, "" ] }) do
      assert_raises(Engines::RateLimited) { sites(:myanonamouse).adapter.fetch(MAM_ID) }
    end

    stub_tracker({ "/jsonLoad.php" => [ 200, { "error" => "Rate Limit for other users exceeded" }.to_json ] }) do
      error = assert_raises(Engines::RateLimited) { sites(:myanonamouse).adapter.fetch(MAM_ID) }
      assert_equal "MyAnonamouse asked us to slow down.", error.message
      assert sites(:myanonamouse).reload.paused_for_rate_limited?
    end
  end

  test "any 3xx answer asks for a new cookie" do
    [ 300, 304, 305, 399 ].each do |code|
      stub_tracker({ "/jsonLoad.php" => [ code, "" ] }) do
        assert_raises(Engines::AccessDenied, code.to_s) { sites(:myanonamouse).adapter.fetch(MAM_ID) }
      end
    end
  end

  test "an empty mam_id pair is a blank cookie, alone or inside a Cookie header" do
    [ "mam_id=", "mam_id=;", "uid=98765; mam_id=", "uid=98765; mam_id=; path=/", "MAM_ID=" ].each do |value|
      assert_equal "", Engines::Myanonamouse.extract_mam_id(value), value
      error = assert_raises(Engines::AccessDenied, value) { sites(:myanonamouse).adapter.fetch(value) }
      assert_match "needs your mam_id", error.message
    end
  end

  test "a real 429 pauses the site for as long as Retry-After asks, not a flat five minutes" do
    site = sites(:myanonamouse)
    Engines::Http.resolver = ->(_) { [ "93.184.216.34" ] }
    limited = Net::HTTPTooManyRequests.new("1.1", "429", "Too Many Requests").tap { _1["Retry-After"] = "1800" }
    original = Net::HTTP.instance_method(:request)
    Net::HTTP.define_method(:request) { |_request| limited }

    assert_raises(Engines::RateLimited) { site.adapter.fetch(MAM_ID) }
    site.reload
    assert site.paused_for_rate_limited?
    assert_in_delta 30.minutes.from_now, site.paused_until, 5
  ensure
    Net::HTTP.define_method(:request, original)
    Engines::Http.resolver = ->(host) { Resolv.getaddresses(host) }
  end

  test "a rotated cookie is saved even when the answer is unusable or the snapshot fails" do
    rotated = "rotated987%2Fxyz%3D"
    headers = { "Set-Cookie" => "mam_id=#{rotated}; path=/" }
    body = file_fixture("myanonamouse/json_load.json").read
    connection = nil
    stub_tracker({ "/jsonLoad.php" => [ 200, body ] }) do
      connection = Connection.connect!(user: users(:admin), site: sites(:myanonamouse), api_key: MAM_ID)
    end

    malformed = JSON.parse(body).merge("uploaded_bytes" => "lots").to_json
    stub_tracker({ "/jsonLoad.php" => [ 200, malformed, headers ] }) do
      assert_not connection.poll!
    end
    assert_equal rotated, connection.reload.credential
    assert connection.failure_count.positive?

    next_cookie = "next654%2Fuvw%3D"
    # The snapshot can't be written (the database refuses it), after the tracker answered well.
    connection.reload.define_singleton_method(:record) { |*| raise ActiveRecord::StatementInvalid, "snapshot refused" }
    stub_tracker({ "/jsonLoad.php" => [ 200, body, { "Set-Cookie" => "mam_id=#{next_cookie}; path=/" } ] }) do
      assert_raises(ActiveRecord::StatementInvalid) { connection.poll! }
    end
    assert_equal next_cookie, connection.reload.credential
  end

  test "an older poll's rotated cookie does not overwrite a credential saved since" do
    body = file_fixture("myanonamouse/json_load.json").read
    connection = nil
    stub_tracker({ "/jsonLoad.php" => [ 200, body ] }) do
      connection = Connection.connect!(user: users(:admin), site: sites(:myanonamouse), api_key: MAM_ID)
    end
    stats = stub_tracker({ "/jsonLoad.php" => [ 200, body, { "Set-Cookie" => "mam_id=from-old-request; path=/" } ] }) do
      sites(:myanonamouse).adapter.fetch(MAM_ID)
    end

    polling = Connection.find(connection.id)
    replacing = Connection.find(connection.id)
    adapter = Object.new
    adapter.define_singleton_method(:fetch) do |*, **|
      replacing.update!(credential: "newer-key")
      stats
    end
    polling.site.define_singleton_method(:adapter) { adapter }

    snapshots = connection.snapshots.count
    assert_no_event_reported("poll.succeeded") do
      assert_no_event_reported("poll.failed") { assert_nil polling.poll! }
    end
    assert_equal "newer-key", connection.reload.credential
    assert_equal snapshots, connection.snapshots.count
  end

  test "a rotated cookie is saved on every kind of bad answer" do
    body = file_fixture("myanonamouse/json_load.json").read
    connection = nil
    stub_tracker({ "/jsonLoad.php" => [ 200, body ] }) do
      connection = Connection.connect!(user: users(:admin), site: sites(:myanonamouse), api_key: MAM_ID)
    end

    answers = [
      [ "not json", "mam_id=r1; path=/" ],
      [ { "unexpected" => true }.to_json, "mam_id=r2; path=/" ],
      [ { "Error" => "Error, you are not signed in" }.to_json, "mam_id=r3; path=/" ]
    ]
    answers.each do |text, cookie|
      stub_tracker({ "/jsonLoad.php" => [ 200, text, { "Set-Cookie" => cookie } ] }) { connection.poll! }
      assert_equal cookie[/mam_id=([^;]+)/, 1], connection.reload.credential, text
    end

    stub_tracker({ "/jsonLoad.php" => [ 403, "", { "Set-Cookie" => "mam_id=r4; path=/" } ] }) { connection.poll! }
    assert_equal "r4", connection.reload.credential

    stub_tracker({ "/jsonLoad.php" => [ 200, "not json", { "Set-Cookie" => "mam_id=deleted; path=/" } ] }) { connection.poll! }
    assert_equal "r4", connection.reload.credential
    stub_tracker({ "/jsonLoad.php" => [ 200, "not json", { "Set-Cookie" => "mam_id=r4; path=/" } ] }) { connection.poll! }
    assert_equal "r4", connection.reload.credential
  end

  test "a failed poll that started under a replaced key changes nothing" do
    body = file_fixture("myanonamouse/json_load.json").read
    connection = nil
    stub_tracker({ "/jsonLoad.php" => [ 200, body ] }) do
      connection = Connection.connect!(user: users(:admin), site: sites(:myanonamouse), api_key: MAM_ID)
    end

    polling = Connection.find(connection.id)
    replacing = Connection.find(connection.id)
    adapter = Object.new
    adapter.define_singleton_method(:fetch) do |*, **|
      replacing.update!(credential: "newer-key")
      raise Engines::AccessDenied, "MyAnonamouse returned 403."
    end
    polling.site.define_singleton_method(:adapter) { adapter }

    assert_no_event_reported("poll.failed") { assert_nil polling.poll! }
    connection.reload
    assert_equal "newer-key", connection.credential
    assert connection.ok?
    assert_equal 0, connection.failure_count
    assert_nil connection.error_message
  end

  test "a ratio too big for the old column is stored as it is" do
    payload = JSON.parse(file_fixture("myanonamouse/json_load.json").read).merge("uploaded_bytes" => 9_000_000_000_000_000_000, "downloaded_bytes" => 1)
    stub_tracker({ "/jsonLoad.php" => [ 200, payload.to_json ] }) do
      connection = Connection.connect!(user: users(:admin), site: sites(:myanonamouse), api_key: MAM_ID)
      assert_equal BigDecimal("9000000000000000000"), connection.snapshots.sole.reload.ratio
    end
  end

  test "neither the submitted nor a rotated cookie, nor anything else the tracker wrote, reaches a saved error" do
    rotated = "rotated-secret-987"
    connection = nil
    stub_tracker({ "/jsonLoad.php" => tracker_file("myanonamouse", "json_load") }) do
      connection = Connection.connect!(user: users(:admin), site: sites(:myanonamouse), api_key: MAM_ID)
    end
    headers = { "Set-Cookie" => "mam_id=#{rotated}; path=/" }

    [ { "Error" => "Session #{rotated} / #{MAM_ID} is not signed in, tracker-text-1" },
      { "error" => "Weird failure for #{rotated} #{MAM_ID} tracker-text-2" } ].each do |payload|
      connection.update!(status: :ok, failure_count: 0, credential: MAM_ID)
      stub_tracker({ "/jsonLoad.php" => [ 200, payload.to_json, headers ] }) { connection.reload.poll! }

      assert_equal rotated, connection.reload.credential, "the rotated cookie is kept"
      assert_no_match(/#{Regexp.escape(rotated)}|#{Regexp.escape(MAM_ID)}|tracker-text/, connection.error_message)
    end

    stub_tracker({ "/jsonLoad.php" => [ 200, { "Error" => "Rate Limit #{rotated} tracker-text-3" }.to_json, headers ] }) do
      error = assert_raises(Engines::RateLimited) { sites(:myanonamouse).adapter.fetch(MAM_ID) }
      assert_no_match(/#{Regexp.escape(rotated)}|tracker-text/, error.message)
    end
  end

  test "totals and counts below zero are an answer Sherlock doesn't understand" do
    base = JSON.parse(file_fixture("myanonamouse/json_load.json").read)
    [ base.merge("uploaded_bytes" => -1), base.merge("downloaded_bytes" => -5), base.merge("seedbonus" => -3),
      base.deep_merge("snatch_summary" => { "leeching" => { "count" => -1 } }) ].each do |payload|
      stub_tracker({ "/jsonLoad.php" => [ 200, payload.to_json ] }) do
        assert_raises(Engines::Error) { sites(:myanonamouse).adapter.fetch(MAM_ID) }
      end
    end
  end

  test "a tracker switched to the user script or turned off while the request is out saves no key" do
    site = sites(:myanonamouse)
    site.update!(availability: :everyone)
    alice = users(:alice)

    {
      "the user script" => -> { Site.find(site.id).use_user_script!(keep: nil) },
      "off" => -> { Site.find(site.id).update_availability!("off") }
    }.each do |name, change|
      Site.find(site.id).update!(key_owner: :member, availability: :everyone)
      fresh = Site.find(site.id)
      interrupt_request(fresh, change)

      error = assert_raises(Engines::Error, "connect while #{name}") { Connection.connect!(user: alice, site: fresh, api_key: "mam-secret") }
      assert_match "can't be added", error.message
      assert_not alice.connections.exists?(site:), "no connection saved for #{name}"

      connection = alice.connections.create!(site:, credential: "old-key", external_user_id: "98765", external_username: "mouseuser")
      replacing = Connection.find(connection.id)
      interrupt_request(replacing.site, change)
      Site.find(site.id).update!(key_owner: :member, availability: :everyone)
      assert_raises(Engines::Error, "replace while #{name}") { replacing.replace_key!("mam-secret") }
      assert_not_equal "mam-secret", connection.reload.credential, "the new key isn't stored for #{name}"
      assert_empty connection.snapshots, "no snapshot from the refused replacement"
      connection.destroy!
    end
  end

  test "a replacement answer is dropped when a newer key was saved before its snapshot" do
    connection = nil
    stub_tracker({ "/jsonLoad.php" => tracker_file("myanonamouse", "json_load") }) do
      connection = Connection.connect!(user: users(:admin), site: sites(:myanonamouse), api_key: MAM_ID)
      snapshots = connection.snapshots.count
      locks = 0
      connection.define_singleton_method(:with_lock) do |*args, &block|
        # The key is saved in the first step; this lock is the snapshot's, after it.
        Connection.where(id:).update_all(credential: "newer-key") if (locks += 1) == 1
        super(*args, &block)
      end

      connection.replace_key!("replacement-key")
      assert_equal "newer-key", connection.reload.credential
      assert_equal snapshots, connection.snapshots.count, "no snapshot from the older replacement"
    end
  end

  test "an answer that isn't a clean account is refused whole, and its rotated cookie is still kept" do
    base = JSON.parse(file_fixture("myanonamouse/json_load.json").read)
    bucket = ->(change) { base.deep_merge("snatch_summary" => change) }
    refused = {
      "fractional upload" => base.merge("uploaded_bytes" => 1.5),
      "whole float upload" => base.merge("uploaded_bytes" => 5.0),
      "fractional download" => base.merge("downloaded_bytes" => 2.5),
      "null upload" => base.merge("uploaded_bytes" => nil),
      "blank download" => base.merge("downloaded_bytes" => ""),
      "boolean upload" => base.merge("uploaded_bytes" => true),
      "text upload" => base.merge("uploaded_bytes" => "lots"),
      "negative download" => base.merge("downloaded_bytes" => -1),
      "two nulls" => base.merge("uploaded_bytes" => nil, "downloaded_bytes" => nil),
      "null uid" => base.merge("uid" => nil),
      "blank uid" => base.merge("uid" => ""),
      "null username" => base.merge("username" => nil),
      "blank username" => base.merge("username" => "  "),
      "number username" => base.merge("username" => 5),
      "boolean bonus" => base.merge("seedbonus" => true),
      "blank bonus" => base.merge("seedbonus" => ""),
      "negative bonus" => base.merge("seedbonus" => -3),
      "summary as text" => base.merge("snatch_summary" => "none"),
      "bucket as text" => bucket.({ "sSat" => "many" }),
      "fractional count" => bucket.({ "leeching" => { "count" => 1.5 } }),
      "negative count" => bucket.({ "leeching" => { "count" => -1 } }),
      "text count" => bucket.({ "leeching" => { "count" => "x" } }),
      "boolean count" => bucket.({ "leeching" => { "count" => true } }),
      "count past integer" => bucket.({ "leeching" => { "count" => 2_147_483_648 } }),
      "huge count string" => bucket.({ "leeching" => { "count" => "99999999999999999999999" } }),
      "seeding past integer" => bucket.({ "sSat" => { "count" => 2_000_000_000 }, "upAct" => { "count" => 2_000_000_000 } }),
      "total past bigint" => base.merge("uploaded_bytes" => 2**63),
      "bonus past numeric(16,2)" => base.merge("seedbonus" => "123456789012345"),
      "bonus that rounds past numeric(16,2)" => base.merge("seedbonus" => "99999999999999.995"),
      "bonus as list" => base.merge("seedbonus" => [ 1 ]),
      "bonus as object" => base.merge("seedbonus" => { "a" => 1 })
    }
    headers = { "Set-Cookie" => "mam_id=rotated-clean-check; path=/" }

    refused.each do |name, payload|
      stub_tracker({ "/jsonLoad.php" => [ 200, payload.to_json, headers ] }) do
        error = assert_raises(Engines::Error, name) { sites(:myanonamouse).adapter.fetch(MAM_ID) }
        assert_equal "MyAnonamouse sent a response Sherlock doesn't understand.", error.message, name
        assert_equal "rotated-clean-check", error.rotated_credential, "#{name} keeps the rotation"
      end
    end

    edge = base.merge("uploaded_bytes" => 2**63 - 1, "snatch_summary" => { "leeching" => { "count" => 2**31 - 1 } })
    stub_tracker({ "/jsonLoad.php" => [ 200, edge.to_json ] }) do
      stats = sites(:myanonamouse).adapter.fetch(MAM_ID)
      assert_equal [ 2**63 - 1, 2**31 - 1 ], [ stats.uploaded, stats.leeching ], "the largest values the columns hold are fine"
    end

    clean = base.merge("uid" => "98765", "uploaded_bytes" => "53883523816356", "seedbonus" => "33425.5", "snatch_summary" => nil)
    stub_tracker({ "/jsonLoad.php" => [ 200, clean.to_json ] }) do
      stats = sites(:myanonamouse).adapter.fetch(MAM_ID)
      assert_equal [ "98765", 53_883_523_816_356, BigDecimal("33425.5"), nil ], [ stats.external_user_id, stats.uploaded, stats.bonus_points, stats.seeding ]
    end
  end

  test "a poll queued before the admin switched the tracker to the user script does nothing" do
    site = sites(:myanonamouse)
    site.update!(availability: :everyone)
    alice = users(:alice)
    connection = stub_tracker({ "/jsonLoad.php" => tracker_file("myanonamouse", "json_load") }) do
      Connection.connect!(user: alice, site:, api_key: MAM_ID)
    end
    connection.update_columns(polled_at: 2.hours.ago)
    Site.find(site.id).use_user_script!(keep: nil)
    switched = Connection.find(connection.id)
    before = [ switched.status, switched.error_message, switched.polled_at, switched.failure_count ]
    assert_equal "needs_check", switched.status

    # No request is made: the stub has no answers, so a request would raise.
    queued = Connection.find(connection.id)
    stub_tracker({}) { assert_nil queued.poll! }
    after = Connection.find(connection.id)
    assert_equal before, [ after.status, after.error_message, after.polled_at, after.failure_count ]
  end

  test "switching MyAnonamouse's mode takes the site's lock before touching connections" do
    site = Site.find(sites(:myanonamouse).id)
    locks = []
    site.define_singleton_method(:lock!) { |*args| locks << :site; super(*args) }
    site.define_singleton_method(:update!) { |*args, **options| locks << :site_written; super(*args, **options) }

    site.use_user_script!(keep: nil)
    assert_equal [ :site, :site_written ], locks, "locked first, written last"

    locks.clear
    site.use_member_keys!
    assert_equal [ :site, :site_written ], locks
  end

  test "switching MyAnonamouse to the user script keeps only the saving admin's cookie, as on other trackers" do
    second_admin = users(:alice).tap { _1.update!(is_admin: true) }
    site = sites(:myanonamouse)
    site.update!(availability: :everyone)
    add = ->(user, credential) { user.connections.create!(site:, credential:, external_user_id: user.id.to_s, external_username: user.username, status: :ok) }
    saving = add.(users(:admin), "admin-cookie")
    other = add.(second_admin, "second-admin-cookie")

    site.use_user_script!(keep: users(:admin))

    assert_equal "admin-cookie", saving.reload.credential
    assert_nil other.reload.credential
    assert_equal "needs_check", other.status
  end

  test "the admin problem list reads the session cookie switch message only for MyAnonamouse" do
    helper = ApplicationController.helpers
    switch = "MyAnonamouse now needs your own session cookie. Add it to keep tracking."
    assert_equal "The site switched to members' own keys. Key not added yet.", helper.neutral_problem(switch, sites(:myanonamouse))
    assert_equal "The site switched to members' own keys. Key not added yet.", helper.neutral_problem("Redacted now needs your own API key. Add it to keep tracking.", sites(:redacted))
    assert_equal "Redacted now needs their own session cookie. Add it to keep tracking.", helper.neutral_problem("Redacted now needs your own session cookie. Add it to keep tracking.", sites(:redacted))
    assert_equal "MyAnonamouse now needs their own session cookie. Add it to keep tracking. Extra.", helper.neutral_problem("#{switch} Extra.", sites(:myanonamouse))
  end

  test "a session cookie site words its missing credential as a session cookie, other trackers keep their text" do
    mam = sites(:myanonamouse)
    mam.use_member_keys!
    users(:newbie).connections.create!(site: mam, external_user_id: "5", external_username: "n", status: :ok)
    mam.use_user_script!(keep: nil)
    mam.use_member_keys!
    assert_match "now needs your own session cookie. Add it to keep tracking.", mam.connections.find_by(user: users(:newbie)).error_message

    hd = sites(:hdbits)
    hd.use_member_keys!
    users(:newbie).connections.create!(site: hd, external_user_id: "6", external_username: "n", status: :ok)
    hd.update!(is_user_script_supported: true)
    hd.use_user_script!(keep: nil)
    hd.use_member_keys!
    assert_match "now needs your own API key. Add it to keep tracking.", hd.connections.find_by(user: users(:newbie)).error_message
  end

  test "announce host matches t.myanonamouse.net" do
    assert sites(:myanonamouse).tracker_host?("t.myanonamouse.net")
  end

  private
    # Makes the next request of this site's adapter wait for `change` (the admin switching the tracker)
    # before it answers with the fixture's stats.
    def interrupt_request(site, change)
      stats = stub_tracker({ "/jsonLoad.php" => tracker_file("myanonamouse", "json_load") }) { sites(:myanonamouse).adapter.fetch(MAM_ID) }
      adapter = Object.new
      adapter.define_singleton_method(:fetch) { |*, **| change.call; stats }
      site.define_singleton_method(:adapter) { adapter }
    end
end
