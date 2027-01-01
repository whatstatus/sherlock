require "test_helper"

# Luminarr runs UNIT3D 9.2.0 and UNIT3D-Announce. It is registered in db/seeds.rb, so these run the
# seeds. Every answer is made up and nothing reaches Luminarr.
class LuminarrTest < ActiveSupport::TestCase
  GIB = 1024**3
  TIB = 1024**4

  setup do
    @resolver = Engines::Http.resolver
    Engines::Http.resolver = ->(_) { [ "93.184.216.34" ] }
    silence_warnings { Rails.application.load_seed }
    @site = Site.find_by!(slug: "luminarr")
  end

  teardown { Engines::Http.resolver = @resolver }

  test "it is seeded as a UNIT3D tracker that starts off" do
    assert_equal [ "Luminarr", "LUME", "unit3d", "beta", "off" ], @site.values_at(:name, :short_name, :engine, :tier, :availability)
    assert_equal "https://luminarr.me", @site.base_url
    assert_equal "https://luminarr.me", @site.api_key_url
    assert_equal "#7891d1", @site.default_color
    assert_equal 1, @site.requests_per_poll
    assert @site.is_required_ratio_supported?
    assert @site.tracker_host?("luminarr.me")
  end

  test "status checks start off, with the website and IRC filled in and no guessed announce URL" do
    targets = @site.status_targets.index_by(&:kind)

    assert_equal "https://luminarr.me", targets["website"].url
    assert_equal "ircs://irc.luminarr.me:6697", targets["irc"].url
    assert_nil targets["tracker"].url
    assert targets.values.none?(&:is_enabled?)
  end

  test "a poll is one GET /api/user with the key as a Bearer token" do
    stub_tracker({ "/api/user" => tracker_file("unit3d", "user") }) do |requests|
      stats = @site.adapter.fetch("fake-key")

      assert_equal "moriarty", stats.external_username
      assert_equal 1_352_399_302_164, stats.uploaded
      assert_equal 550_292_684_800, stats.downloaded
      assert_equal 1, requests.size
      assert_equal "https://luminarr.me/api/user", requests.first[:uri].to_s
      assert_equal "Bearer fake-key", requests.first[:headers]["Authorization"]
    end
  end

  # The mocked body is a bencoded failure like UNIT3D-Announce sends. This shows only how Sherlock judges
  # a 200, not how Luminarr answers.
  test "a tracker check counts a mocked HTTP 200 as up" do
    url = "https://luminarr.me/announce/#{"x" * 32}"
    target = @site.status_targets.find_by!(kind: "tracker")
    target.update!(url:)

    body = "d14:failure reason18:Invalid 'info_hash'.8:intervali5400e12:min intervali5400ee"
    sent = []
    assert_equal "up", answering(body, sent) { target.test.result }
    assert_equal [ "luminarr.me", "/announce/#{"x" * 32}" ], [ sent.first["host"], sent.first.path ]
  end

  test "seeding again keeps the admin's availability and status check settings" do
    @site.update!(availability: "everyone")
    urls = { "website" => "https://status.example/web", "tracker" => "https://status.example/announce",
             "irc" => "ircs://irc.example:7000" }
    @site.status_targets.each { _1.update!(url: urls.fetch(_1.kind), is_enabled: _1.kind != "irc") }

    silence_warnings { Rails.application.load_seed }

    assert_equal "everyone", @site.reload.availability
    assert_equal urls, @site.status_targets.to_h { [ _1.kind, _1.url ] }
    assert_equal({ "website" => true, "tracker" => true, "irc" => false }, @site.status_targets.to_h { [ _1.kind, _1.is_enabled? ] })
  end

  # Luminarr's buffer is how much more the member can download before falling below its 0.6 minimum.
  test "buffer counts at the 0.6 minimum ratio, for stored snapshots too" do
    connection = users(:alice).connections.create!(site: @site, credential: "fake-key", external_username: "moriarty", external_user_id: "moriarty")
    body = { username: "moriarty", uploaded: "3.00 TiB", downloaded: "600.00 GiB", ratio: "5.12", buffer: "4.41 TiB" }
    connection.snapshots.create!(uploaded: 2 * TIB, downloaded: 600 * GIB, created_at: 2.hours.ago)
    stats = stub_tracker({ "/api/user" => [ 200, body.to_json ] }) { @site.adapter.fetch("fake-key") }
    connection.snapshots.create!(uploaded: stats.uploaded, downloaded: stats.downloaded, created_at: 1.minute.ago)

    before, after = (2 * TIB / 0.6r).floor - 600 * GIB, 5 * TIB - 600 * GIB
    assert_equal after, connection.latest_snapshot.buffer
    assert_equal [ before, after ], connection.history("day").points.map { _1[:buffer] }
    assert_equal (TIB / 0.6r).floor, connection.change(since: 1.hour.ago).buffer
  end

  private
    # Answers every request with a 200 and this body, without opening a connection.
    def answering(body, sent)
      response = Net::HTTPOK.new("1.1", "200", "OK")
      response.define_singleton_method(:body) { body }
      original = Net::HTTP.instance_method(:request)
      Net::HTTP.define_method(:request) { |request| sent << request and response }
      yield
    ensure
      Net::HTTP.define_method(:request, original)
    end
end
