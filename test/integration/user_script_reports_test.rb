require "test_helper"

class UserScriptReportsTest < ActionDispatch::IntegrationTest
  setup do
    @alice = users(:alice)
    @token = @alice.user_script_token!
  end

  test "the script is served from the app's host and sends reports there, never from the status page" do
    host! Rails.configuration.x.app_host
    get user_script_path
    assert_response :success
    assert_includes response.body, "// @connect      #{Rails.configuration.x.app_host}\n"

    get user_script_source_path
    assert_response :success
    assert_equal "text/plain", response.media_type
    assert_includes response.body, "// @connect      #{Rails.configuration.x.app_host}\n"

    host! "whatstatus.info"
    get user_script_path
    assert_response :not_found
  end

  test "the script leaves out a tracker this release has no parser for" do
    sites(:gazellegames).update!(is_user_script_supported: true)
    host! Rails.configuration.x.app_host
    get user_script_path
    assert_response :success
    assert_not_includes response.body, sites(:gazellegames).base_url
    assert_includes response.body, sites(:passthepopcorn).base_url
  end

  test "the first report adds the tracker as self-reported, and another within the hour is dropped" do
    report stats: { uploaded: 12469341468282, downloaded: 11615460738151, ratio: "1.0735", required_ratio: "0.60", seeding: 1 }
    assert_response :success
    assert_equal true, response.parsed_body["saved"]

    connection = @alice.connections.find_by!(site: sites(:passthepopcorn))
    snapshot = connection.snapshots.sole
    assert_equal [ "dewey", "24871" ], [ connection.external_username, connection.external_user_id ]
    assert snapshot.source_user_script?
    assert_equal [ 12469341468282, BigDecimal("0.6"), 1 ], [ snapshot.uploaded, snapshot.required_ratio, snapshot.seeding ]
    assert_nil snapshot.bonus_points, "not sent stays nil, never 0"

    report stats: { uploaded: 2, downloaded: 1 }
    assert_equal false, response.parsed_body["saved"]
    assert_equal 1, connection.snapshots.count

    travel Connection::REPORT_INTERVAL + 1.minute do
      report stats: { uploaded: 12469341468283, downloaded: 11615460738151 }
      assert_equal 2, connection.snapshots.count
    end
  end

  test "the script's version is when the script last changed, not the release" do
    config = Rails.configuration.x
    running = [ config.version, config.user_script_version ]
    host! Rails.configuration.x.app_host
    config.user_script_version = "2026.12.5.1242"
    [ "v1.0.13", "v1.0.14" ].each do |version|
      config.version = version
      get user_script_path
      assert_includes response.body, "// @version      2026.12.5.1242\n", version
    end
  ensure
    config.version, config.user_script_version = running
  end

  test "a wrong, unlinked or disabled user's token is refused" do
    [ "nope", nil ].each do |token|
      report token:, stats: { uploaded: 2, downloaded: 1 }
      assert_response :unauthorized
    end

    @alice.unlink_user_scripts!
    report stats: { uploaded: 2, downloaded: 1 }
    assert_response :unauthorized

    @token = @alice.user_script_token!
    @alice.disable!
    report stats: { uploaded: 2, downloaded: 1 }
    assert_response :unauthorized
    assert_empty @alice.connections.where(site: sites(:passthepopcorn))
  end

  test "reports for trackers Sherlock reads itself, or with bad numbers, save nothing" do
    report site: "redacted", stats: { uploaded: 2, downloaded: 1 }
    assert_response :not_found

    [ { uploaded: 2 }, { uploaded: -1, downloaded: 1 }, { uploaded: "lots", downloaded: 1 }, { uploaded: 2, downloaded: 1, ratio: "NaN" } ].each do |stats|
      report(stats:)
      assert_response :unprocessable_entity, stats.inspect
    end
    assert_empty @alice.connections.where(site: sites(:passthepopcorn))
  end

  test "a report for another account on the same tracker doesn't join its history" do
    report stats: { uploaded: 2, downloaded: 1 }
    report user_id: "1", stats: { uploaded: 5, downloaded: 1 }
    assert_response :unprocessable_entity
    connection = @alice.connections.find_by!(site: sites(:passthepopcorn))
    assert_equal 1, connection.snapshots.count
    assert_equal "That's another PassThePopcorn account than dewey.", connection.reload.error_message, "shown on the tracker's settings"
  end

  test "what the script couldn't read shows on Sherlock until the next saved report" do
    report stats: { uploaded: 2, downloaded: 1 }
    connection = @alice.connections.find_by!(site: sites(:passthepopcorn))

    report stats: nil, error: "Couldn't find uploaded and downloaded on your profile."
    assert_response :success
    assert_equal 1, connection.snapshots.count
    assert_equal "Couldn't find uploaded and downloaded on your profile.", connection.reload.error_message
    sign_in_as @alice
    get connection_path(connection)
    assert_select "[role=alert]", text: /Couldn't find uploaded and downloaded/

    travel Connection::REPORT_INTERVAL + 1.minute do
      report stats: { uploaded: 3, downloaded: 1 }
      assert_nil connection.reload.error_message
    end
  end

  test "a tracker set up with the script waits in the sidebar until its first report" do
    sign_in_as @alice
    post site_connection_path(site_slug: "passthepopcorn")
    get settings_user_script_path
    assert_select "nav a[href='#{new_site_connection_path(site_slug: "passthepopcorn")}']", text: /Waiting/

    report stats: { uploaded: 2, downloaded: 1 }
    assert_empty @alice.pending_connections
    get settings_user_script_path
    assert_select "nav a", text: /Waiting/, count: 0
  end

  test "user-script trackers have no leaderboard" do
    report stats: { uploaded: 2, downloaded: 1 }
    sign_in_as @alice
    get leaderboard_path(site: "passthepopcorn")
    assert_response :success
    assert_select "a[href*='site=passthepopcorn']", 0
  end

  test "the log never names the member's tracker account" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    filtered = filter.filter("username" => "dewey", "user_id" => "24871", "invited_by_user_id" => "7", "site" => "passthepopcorn")
    assert_equal({ "username" => "[FILTERED]", "user_id" => "[FILTERED]", "invited_by_user_id" => "7", "site" => "passthepopcorn" }, filtered)
  end

  test "imported history only fills in what Sherlock is missing, once, and stays when the member turns it off" do
    report stats: { uploaded: 300, downloaded: 100 }, history_available: true
    assert_equal "undecided", response.parsed_body["history"]
    connection = @alice.connections.find_by!(site: sites(:passthepopcorn))
    ms = ->(time) { (time.to_f * 1000).to_i }
    points = [
      { at: ms.(2.days.ago), uploaded: 100, downloaded: 40, bonus_points: 7 },
      { at: ms.(1.day.ago), uploaded: 200, downloaded: 0 },
      { at: ms.(1.minute.from_now), uploaded: 250, downloaded: 90 }
    ]

    travel 1.hour do
      import_history(points:, user_id: "1")
      assert_response :unprocessable_entity, "another account's history"

      import_history(points:)
      assert_equal 2, response.parsed_body["added"], "nothing from after the last collected update"
      import_history(points:)
      assert_equal 0, response.parsed_body["added"], "importing again adds nothing"
    end

    history = connection.snapshots.source_tracker_history.order(:created_at)
    assert_equal [ [ 100, 40, BigDecimal("2.5"), BigDecimal(7) ], [ 200, 0, nil, nil ] ],
      history.map { [ _1.uploaded, _1.downloaded, _1.ratio, _1.bonus_points ] }
    assert connection.reload.history_wanted?

    sign_in_as @alice
    delete settings_connection_history_import_path(connection)
    assert_equal 3, connection.snapshots.count, "the imported updates and the collected one stay"
    assert connection.reload.history_declined?

    post settings_connection_history_import_path(connection)
    connection.update_column(:polled_at, 2.hours.ago)
    report stats: { uploaded: 310, downloaded: 100 }, history_available: true
    assert_equal true, response.parsed_body["history_needed"], "turned back on, so the script sends it again"

    connection.update_column(:polled_at, 2.hours.ago)
    report stats: { uploaded: 320, downloaded: 100 }, history_available: false
    assert_equal [ true, false ], response.parsed_body.values_at("saved", "history_needed"), "no graphs, so just the update"
  end

  test "after the member was away, the next report asks for history and fills only the gap" do
    start = Time.utc(2026, 11, 2, 10, 20)
    ms = ->(time) { (time.to_f * 1000).to_i }
    totals = ->(connection) { connection.snapshots.chronological.map { [ _1.created_at.strftime("%d %H:%M"), _1.uploaded, _1.downloaded ] } }

    travel_to start
    report stats: { uploaded: 300, downloaded: 100, seeding: 5 }, history_available: true
    import_history(points: [])
    connection = @alice.connections.find_by!(site: sites(:passthepopcorn))

    travel_to start + 2.hours
    report stats: { uploaded: 310, downloaded: 100, seeding: 5 }, history_available: true
    assert_equal false, response.parsed_body["history_needed"], "browsing on, so nothing is missing"

    travel_to start + 1.day
    report stats: { uploaded: 400, downloaded: 100, seeding: 7 }, history_available: true
    assert_equal true, response.parsed_body["history_needed"]
    travel 1.hour
    report stats: { uploaded: 400, downloaded: 100, seeding: 7 }, history_available: true
    assert_equal true, response.parsed_body["history_needed"], "asked again until an import arrives"

    import_history(points: [
      { at: ms.(start + 125.minutes), uploaded: 311, downloaded: 100 },
      { at: ms.(start + 9.hours), uploaded: 350, downloaded: 100 },
      { at: ms.(start + 12.hours), uploaded: 401, downloaded: 99 },
      { at: ms.(start + 26.hours), uploaded: 402, downloaded: 100 }
    ])
    assert_equal [ [ "02 10:20", 300, 100 ], [ "02 12:20", 310, 100 ], [ "02 19:20", 350, 100 ], [ "02 22:20", 400, 100 ],
      [ "03 10:20", 400, 100 ], [ "03 11:20", 400, 100 ] ], totals.(connection),
      "nothing in an hour with an update or after the last one, and totals stay between the updates around them"

    days = connection.reload.history("month").points
    assert_equal [ 5, 7 ], days.map { _1[:seeding] }, "a day ending on imported history keeps the stats collected that day"
    assert_equal [ nil, 2 ], days.map { _1.delta(:seeding) }

    travel 1.hour
    report stats: { uploaded: 410, downloaded: 100 }, history_available: true
    assert_equal false, response.parsed_body["history_needed"], "filled, so the script stops sending it"
  end

  test "imported history keeps a huge ratio, as snapshots.ratio is a plain numeric" do
    report stats: { uploaded: 300, downloaded: 100 }, history_available: true
    connection = @alice.connections.find_by!(site: sites(:passthepopcorn))
    at = (2.days.ago.to_f * 1000).to_i

    travel 1.hour do
      import_history(points: [ { at:, uploaded: 5 * 10**10, downloaded: 1 } ])
      assert_equal 1, response.parsed_body["added"]
    end

    assert_equal BigDecimal(5 * 10**10), connection.snapshots.source_tracker_history.sole.ratio
  end

  test "on a tracker with an API, members switch to the script while the admin keeps their key" do
    hdbits = sites(:hdbits)
    hdbits.update!(is_user_script_supported: true, availability: :everyone)
    admin, alice = users(:admin), users(:alice)
    own = admin.connections.create!(site: hdbits, credential: "admin-passkey", external_user_id: "1", external_username: "boss")
    member = alice.connections.create!(site: hdbits, credential: "alice-passkey", external_user_id: "24871", external_username: "dewey")

    hdbits.use_user_script!(keep: admin)

    assert_nil member.reload.credential, "a member's passkey is deleted"
    assert member.needs_check?
    assert_equal "admin-passkey", own.reload.credential
    assert_includes Connection.pollable, own
    assert_not_includes Connection.pollable, member
    assert_raises(Engines::Error) { Connection.connect!(user: users(:bob), site: hdbits, api_key: "bob-passkey") }

    member.update_column(:polled_at, 2.hours.ago)
    report site: "hdbits", stats: { uploaded: 2, downloaded: 1 }
    assert_equal true, response.parsed_body["saved"]
    assert member.reload.ok?
    assert member.latest_snapshot.source_user_script?

    @token = admin.user_script_token!
    report site: "hdbits", user_id: "1", stats: { uploaded: 9, downloaded: 1 }
    assert_response :unprocessable_entity, "the admin's account is read with their key"
    assert_empty own.snapshots
    assert_equal %w[passthepopcorn], response.parsed_body["sites"], "so the admin's script stops reporting HDBits"
  end

  private
    def report(token: @token, site: "passthepopcorn", user_id: "24871", stats:, **extra)
      post user_script_reports_path, params: { site:, user_id:, username: "dewey", stats:, **extra }, as: :json,
        headers: { "Authorization" => ("Bearer #{token}" if token) }.compact
    end

    def import_history(points:, user_id: "24871")
      post user_script_history_path, params: { site: "passthepopcorn", user_id:, points: }, as: :json,
        headers: { "Authorization" => "Bearer #{@token}" }
    end
end
