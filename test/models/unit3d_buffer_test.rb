require "test_helper"

# UNIT3D shows a member's buffer as uploaded / minimum ratio - downloaded. Its API doesn't report the
# ratio, so the trackers whose ratio is known are listed in Site::FIXED_REQUIRED_RATIOS. All numbers
# here are made up.
class Unit3dBufferTest < ActiveSupport::TestCase
  GIB = 1024**3

  setup { silence_warnings { Rails.application.load_seed } }

  { "aither" => 0.4r, "blutopia" => 0.4r, "luminarr" => 0.6r, "onlyencodes" => 0.4r }.each do |slug, minimum|
    test "#{slug} counts its buffer at #{minimum.to_f}" do
      connection = connect(slug)
      connection.snapshots.create!(uploaded: 120 * GIB, downloaded: 30 * GIB, created_at: 2.hours.ago)
      connection.snapshots.create!(uploaded: 240 * GIB, downloaded: 30 * GIB, created_at: 1.minute.ago)

      before, after = [ 120, 240 ].map { (_1 * GIB / minimum).floor - 30 * GIB }
      assert_equal after, connection.latest_snapshot.buffer
      assert_equal [ before, after ], connection.history("day").points.map { _1[:buffer] }
      assert_equal after - before, connection.change(since: 1.hour.ago).buffer
    end
  end

  test "a member below the minimum ratio has a negative buffer" do
    connection = connect("aither")
    connection.snapshots.create!(uploaded: 4 * GIB, downloaded: 30 * GIB)

    assert_equal(-20 * GIB, connection.latest_snapshot.buffer)
    assert_equal [ -20 * GIB ], connection.history("day").points.map { _1[:buffer] }
  end

  test "seeding an existing database turns the ratio on for stored snapshots" do
    site = Site.find_by!(slug: "blutopia")
    site.update!(is_required_ratio_supported: false)
    connection = connect("blutopia")
    connection.snapshots.create!(uploaded: 120 * GIB, downloaded: 30 * GIB)
    assert_equal 90 * GIB, connection.latest_snapshot.buffer
    assert_equal [ 90 * GIB ], connection.history("day").points.map { _1[:buffer] }

    silence_warnings { Rails.application.load_seed }

    assert_equal 270 * GIB, Connection.find(connection.id).latest_snapshot.buffer
  end

  test "a UNIT3D tracker without a listed ratio counts uploaded minus downloaded" do
    connection = connect("lst")
    connection.snapshots.create!(uploaded: 120 * GIB, downloaded: 30 * GIB)

    assert_not connection.site.is_required_ratio_supported?
    assert_equal 90 * GIB, connection.latest_snapshot.buffer
    assert_equal [ 90 * GIB ], connection.history("day").points.map { _1[:buffer] }
  end

  private
    def connect(slug)
      users(:alice).connections.create!(site: Site.find_by!(slug:), credential: "fake-key",
        external_username: "moriarty", external_user_id: "moriarty")
    end
end
