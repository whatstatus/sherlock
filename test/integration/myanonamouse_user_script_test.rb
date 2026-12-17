require "test_helper"
require "open3"

# MyAnonamouse's user script mode (app/views/user_scripts/parsers/_myanonamouse.js.erb). Fixtures only:
# nothing here can tell whether the live site still answers the way the fixture does.
class MyanonamouseUserScriptTest < ActionDispatch::IntegrationTest
  FIXTURE = Rails.root.join("test/fixtures/files/myanonamouse/json_load.json")

  setup do
    @alice = users(:alice)
    @token = @alice.user_script_token!
    @site = sites(:myanonamouse)
  end

  test "the script matches MyAnonamouse and counts the same buckets as the engine" do
    host! Rails.configuration.x.app_host
    get user_script_path
    assert_response :success
    assert_includes response.body, "// @match        https://www.myanonamouse.net/*\n"
    assert_includes response.body, "BUCKETS: #{Engines::Myanonamouse::SNATCH_BUCKETS.to_json}"
    assert_includes response.body, %("myanonamouse": {)
  end

  test "the parser reads the same stats from the fixture as the engine" do
    results = run_parser([
      { status: 200, body: fixture },
      { status: 200, body: fixture.except("snatch_summary").merge("downloaded_bytes" => 0) }
    ])
    stub_tracker({ "/jsonLoad.php" => [ 200, FIXTURE.read ] }) do
      engine = @site.adapter.fetch("any")
      found = results.first.fetch("found")
      stats = found.fetch("stats")

      assert_equal [ engine.external_user_id, engine.external_username ], [ found["userId"], found["username"] ]
      assert_equal [ engine.uploaded, engine.downloaded ], [ stats["uploaded"].to_i, stats["downloaded"].to_i ]
      assert_equal engine.ratio, BigDecimal(stats["ratio"])
      assert_equal engine.bonus_points, BigDecimal(stats["bonus_points"])
      assert_equal engine.user_class, stats["user_class"]
      %w[seeding leeching snatched hit_and_runs uploads].each { assert_equal engine.public_send(_1), stats[_1], _1 }
    end

    stats = results.second.fetch("found").fetch("stats")
    assert_nil stats["ratio"], "no download, no ratio"
    %w[seeding leeching snatched hit_and_runs uploads].each { assert_nil stats[_1], "#{_1} without snatch_summary" }
  end

  test "the parser rounds the ratio like the server and keeps big totals exact" do
    cases = [ [ 201, 20_000 ], [ 1, 3 ], [ 5, 2 ], [ 0, 7 ], [ "9000000000000000001", 3 ], [ "9007199254740993", 9007199254740991 ], [ 53_883_523_816_356, 191_885 ] ]
    results = run_parser(cases.map { |up, down| { status: 200, body: fixture.merge("uploaded_bytes" => up, "downloaded_bytes" => down) } })

    cases.zip(results).each do |(up, down), result|
      stats = result.fetch("found").fetch("stats")
      assert_equal (BigDecimal(up.to_s) / down).round(4), BigDecimal(stats["ratio"]), "#{up} / #{down}"
      assert_equal [ up.to_s, down.to_s ], [ stats["uploaded"], stats["downloaded"] ], "totals are exact digit strings"
    end
    assert_equal "0.0101", results.first.dig("found", "stats", "ratio"), "a tie rounds half up, like BigDecimal"
  end

  test "the parser keeps digit strings exact and refuses a JSON number it can't hold exactly" do
    raw = ->(up, down, extra = "") { %({"uid":98765,"username":"mouseuser","uploaded_bytes":#{up},"downloaded_bytes":#{down}#{extra}}) }
    exact = [ [ "9007199254740993", "9007199254740991" ], [ "9000000000000000001", "3" ], [ "9223372036854775807", "7" ] ]
    unreadable = [
      raw.(9007199254740993, 2),         # a number above 2^53 is rounded by JSON.parse
      raw.(9007199254740992, 2),
      raw.(1.5, 2),
      raw.("1.5", 2),
      raw.(1e30, 2),
      raw.(-1, 2),
      raw.('"9223372036854775808"', 2),  # past bigint
      raw.("01", 2),                     # not JSON: a leading zero
      raw.(5, 2).sub('"uploaded_bytes"', '"uploaded\u005fbytes"').sub(":5", ":9007199254740993"), # escaped key, same rule
      raw.(5, 2, ',"snatch_summary":{"leeching":{"count":9007199254740993}}'),
      raw.(5, 2, ',"snatch_summary":{"leeching":{"count":"2147483648"}}'),
      raw.(5, 2, ',"snatch_summary":{"leeching":{"count":"99999999999999999999999"}}'),
      raw.(5, 2, ',"snatch_summary":{"sSat":{"count":2000000000},"upAct":{"count":2000000000}}'), # seeding adds up past integer
      raw.(5, 2, ',"seedbonus":"123456789012345"'), # more digits than numeric(16,2)
      raw.(5, 2, ',"seedbonus":"99999999999999.995"'), # rounds to cents past the column
      raw.(5, 2, ',"seedbonus":"100000000000000"'),
      raw.(5, 2, ',"seedbonus":[1]'),
      raw.(5, 2, ',"seedbonus":{"a":1}'),
      raw.(5, 2, ',"seedbonus":["1"]')
    ]
    results = run_parser(exact.map { |up, down| { status: 200, raw: raw.(%("#{up}"), down) } } + unreadable.map { { status: 200, raw: _1 } })

    exact.zip(results).each do |(up, down), result|
      stats = result.fetch("found").fetch("stats")
      assert_equal [ up, down ], [ stats["uploaded"], stats["downloaded"] ], "#{up} stays exact as a string"
      assert_equal (BigDecimal(up) / BigDecimal(down)).round(4), BigDecimal(stats["ratio"]), "ratio of #{up} / #{down}"
    end
    unreadable.zip(results.last(unreadable.size)).each do |text, result|
      assert_equal "MyAnonamouse sent an answer the script can't read.", result["error"], text
    end
  end

  test "bonus points are rounded once to cents, and the saved snapshot never overflows" do
    raw = ->(bonus) { %({"uid":98765,"username":"mouseuser","uploaded_bytes":5,"downloaded_bytes":2,"seedbonus":#{bonus}}) }
    inputs = [ '"99999999999999.99"', '"99999999999999.99495"', '"99999999999999.994"', '"0.005"', '"0.004"', '"33425"', "33425.5", "1.005", "0", '"0.995"' ]
    expected = [ "99999999999999.99", "99999999999999.99", "99999999999999.99", "0.01", "0.00", "33425.00", "33425.50", "1.01", "0.00", "1.00" ]
    results = run_parser(inputs.map { { status: 200, raw: raw.(_1) } })
    connection = @alice.connections.create!(site: @site, external_user_id: "98765", external_username: "mouseuser", status: :needs_key)

    inputs.zip(expected, results).each do |input, cents, result|
      sent = result.dig("found", "stats", "bonus_points")
      assert_equal cents, sent, "#{input} is sent as cents"
      # What the report endpoint does with it (it rounds to four places), saved for real.
      saved = connection.snapshots.create!(uploaded: 5, downloaded: 2, bonus_points: BigDecimal(sent).round(4))
      assert_equal BigDecimal(cents), saved.reload.bonus_points, input
      engine = stub_tracker({ "/jsonLoad.php" => [ 200, raw.(input) ] }) { @site.adapter.fetch("any") }
      assert_equal BigDecimal(cents), engine.bonus_points, "the engine agrees on #{input}"
      assert_equal BigDecimal(cents), connection.snapshots.create!(uploaded: 5, downloaded: 2, bonus_points: engine.bonus_points).reload.bonus_points
    end
  end

  test "1e0 and 1.0 parse to the safe integer 1 and are accepted as 1, 1e30 and 1.5 are refused" do
    raw = ->(up) { %({"uid":98765,"username":"mouseuser","uploaded_bytes":#{up},"downloaded_bytes":2}) }
    results = run_parser(%w[1e0 1.0 1E2 1e30 1.5 2.5e0].map { { status: 200, raw: raw.(_1) } })
    assert_equal %w[1 1 100], results.first(3).map { _1.dig("found", "stats", "uploaded") }
    assert_equal [ "MyAnonamouse sent an answer the script can't read." ] * 3, results.last(3).map { _1["error"] }
  end

  test "keys written another way, nested lookalikes and repeated fields don't change what the parser reads" do
    top = %("uid":98765,"username":"mouseuser","downloaded_bytes":2)
    results = run_parser([
      { status: 200, raw: %({#{top},"uploaded_bytes":5,"extra":{"uploaded_bytes":9007199254740993,"count":1.5,"uid":"x"},"snatch_summary":{"leeching":{"count":2,"nested":{"count":1.5}}}}) },
      { status: 200, raw: %({#{top},"uploaded_bytes":5,"uploaded_bytes":7}) },
      { status: 200, raw: %({"uid":98765,"username":"mouseuser","downloaded_bytes":2,"uploaded\u005fbytes":"11"}) }
    ])
    assert_equal [ "5", 2 ], [ results[0].dig("found", "stats", "uploaded"), results[0].dig("found", "stats", "leeching") ], "lookalikes in other objects are ignored"
    assert_equal "7", results[1].dig("found", "stats", "uploaded"), "a repeated field takes its last value, as JSON.parse does (accepted)"
    assert_equal "11", results[2].dig("found", "stats", "uploaded"), "an escaped spelling of a key is the key"
  end

  test "the parser signs out quietly, and says only fixed things about anything else" do
    secret = "tracker-secret-text-123"
    results = run_parser([
      { status: 200, body: { error: "Error, you are not signed in" } },
      { status: 403, body: {} },
      { status: 200, redirected: true, url: "https://www.myanonamouse.net/login.php", body: {} },
      { status: 200, body: { error: "Rate Limit for other users exceeded #{secret}" } },
      { status: 200, body: { Error: "Strange failure #{secret}" } },
      { status: 500, body: {} }
    ])
    assert results.first(3).all? { _1.key?("found") && _1["found"].nil? }, "signed out is not an error"
    assert_match "slow down", results[3].fetch("error")
    assert_equal "MyAnonamouse sent an answer the script can't read.", results[4].fetch("error")
    assert_match "500", results[5].fetch("error")
    assert results.none? { _1["error"].to_s.include?(secret) }, "nothing the tracker wrote is repeated"
  end

  test "the parser refuses an answer that isn't a clean account" do
    bad_summary = ->(change) { fixture.deep_merge("snatch_summary" => change) }
    refused = {
      "an array" => [],
      "null" => nil,
      "a string" => "hello",
      "a number" => 5,
      "no uid and no error" => { "username" => "x" },
      "null uid" => fixture.merge("uid" => nil),
      "blank uid" => fixture.merge("uid" => ""),
      "no username" => fixture.except("username"),
      "blank username" => fixture.merge("username" => "  "),
      "two nulls" => fixture.merge("uploaded_bytes" => nil, "downloaded_bytes" => nil),
      "missing totals" => fixture.except("uploaded_bytes", "downloaded_bytes"),
      "blank total" => fixture.merge("uploaded_bytes" => ""),
      "boolean total" => fixture.merge("uploaded_bytes" => true),
      "negative total" => fixture.merge("downloaded_bytes" => -1),
      "fractional total" => fixture.merge("downloaded_bytes" => 1.5),
      "text total" => fixture.merge("uploaded_bytes" => "lots"),
      "boolean bonus" => fixture.merge("seedbonus" => true),
      "blank bonus" => fixture.merge("seedbonus" => ""),
      "summary as text" => fixture.merge("snatch_summary" => "none"),
      "bucket as text" => bad_summary.({ "sSat" => "many" }),
      "text count" => bad_summary.({ "leeching" => { "count" => "x" } }),
      "negative count" => bad_summary.({ "leeching" => { "count" => -1 } }),
      "fractional count" => bad_summary.({ "leeching" => { "count" => 1.5 } }),
      "boolean count" => bad_summary.({ "leeching" => { "count" => true } })
    }
    results = run_parser(refused.values.map { { status: 200, body: _1 } })

    refused.keys.zip(results).each do |name, result|
      assert_equal "MyAnonamouse sent an answer the script can't read.", result["error"], name
    end
  end

  test "a member's report saves as self-reported, with a ratio too big for the old column" do
    @site.update!(key_owner: :user_script, availability: :everyone)
    post user_script_reports_path, params: { site: "myanonamouse", user_id: "98765", username: "mouseuser",
      stats: { uploaded: 53_883_523_816_356, downloaded: 191_885, ratio: "280811547.6000", bonus_points: "33425", seeding: 691, user_class: "VIP" } },
      as: :json, headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :success
    assert_equal true, response.parsed_body["saved"]

    connection = @alice.connections.find_by!(site: @site)
    assert_nil connection.credential, "no mam_id ever reaches Sherlock"
    snapshot = connection.snapshots.sole
    assert snapshot.source_user_script?
    assert_equal [ BigDecimal("280811547.6"), 691 ], [ snapshot.ratio, snapshot.seeding ]
  end

  test "members switch to the script while the admin keeps their mam_id" do
    @site.update!(availability: :everyone)
    admin = users(:admin)
    own = admin.connections.create!(site: @site, credential: "admin-mam-id", external_user_id: "1", external_username: "boss")
    member = @alice.connections.create!(site: @site, credential: "alice-mam-id", external_user_id: "98765", external_username: "mouseuser")

    @site.use_user_script!(keep: admin)

    assert_nil member.reload.credential, "a member's mam_id is deleted"
    assert_equal "admin-mam-id", own.reload.credential
    assert_includes Connection.pollable, own
    assert_not_includes Connection.pollable, member
  end

  private
    def fixture = JSON.parse(FIXTURE.read)

    # Runs the parser's collect() in Node, with fetch answering each scenario in turn. Answers one
    # { found } or { error } per scenario.
    def run_parser(answers)
      parser = ApplicationController.render(partial: "user_scripts/parsers/myanonamouse", formats: [ :js ], locals: { site: @site })
      script = <<~JS
        const parser = {
        #{parser}
        }
        const answers = #{answers.to_json}
        const results = []
        // Greasemonkey on Firefox doesn't resolve paths against the page, so fetch only takes full URLs.
        globalThis.location = new URL("https://www.myanonamouse.net/")
        ;(async () => {
          for (const answer of answers) {
            globalThis.fetch = async (url) => {
              if (!URL.canParse(url)) throw new TypeError(`Not a full URL: ${url}`)
              return {
                status: answer.status, ok: answer.status >= 200 && answer.status < 300, redirected: !!answer.redirected,
                url: answer.url || "https://www.myanonamouse.net/jsonLoad.php?snatch_summary",
                text: async () => answer.raw ?? JSON.stringify(answer.body),
              }
            }
            try { results.push({ found: (await parser.collect()) ?? null }) } catch (error) { results.push({ error: error.message }) }
          }
          console.log(JSON.stringify(results))
        })()
      JS
      output, status = Open3.capture2e("node", "-e", script)
      assert status.success?, output
      JSON.parse(output)
    end
end
