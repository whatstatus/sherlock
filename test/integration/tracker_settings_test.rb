require "test_helper"

class TrackerSettingsTest < ActionDispatch::IntegrationTest
  test "the tracker settings page shows the color picker" do
    sign_in_as users(:alice)
    get settings_tracker_path(connections(:alice_redacted).site)
    assert_response :success
    assert_match "hex-color-picker", response.body
  end

  test "one page per tracker: members see their own account, admins also see this Sherlock's settings" do
    sign_in_as users(:alice)
    get settings_tracker_path(sites(:redacted))
    assert_select "h3", text: "Your account"
    assert_select "h3", text: "This Sherlock", count: 0
    assert_select "form[action='#{admin_site_path(sites(:redacted))}']", count: 0

    sites(:aither).update!(availability: :off)
    get settings_tracker_path(sites(:aither))
    assert_response :not_found, "a member can't open a tracker that's off"

    get "/settings/trackers/#{connections(:alice_redacted).id}"
    assert_redirected_to settings_tracker_path(sites(:redacted)), "old links by connection id still work"

    sign_in_as users(:admin)
    get settings_tracker_path(sites(:aither))
    assert_response :success
    assert_select "h3", text: "This Sherlock"
    assert_select "a[href='#{new_admin_site_setup_path(sites(:aither))}']", text: /Set up/
    get "/admin/sites/aither"
    assert_redirected_to "/settings/trackers/aither"
  end

  test "picking and resetting a tracker color" do
    sign_in_as users(:alice)
    patch settings_connection_color_path(connections(:alice_redacted)), params: { connection: { color: "#1F7FA6" } }
    assert_redirected_to settings_tracker_path(connections(:alice_redacted).site)
    assert_equal "#1f7fa6", connections(:alice_redacted).reload.display_color

    patch settings_connection_color_path(connections(:alice_redacted)), params: { connection: { color: "chartreuse" } }
    assert_equal "#1f7fa6", connections(:alice_redacted).reload.color

    patch settings_connection_color_path(connections(:alice_redacted)), params: { connection: { color: "" } }
    assert_nil connections(:alice_redacted).reload.color
    assert_equal sites(:redacted).default_color, connections(:alice_redacted).display_color
  end

  test "dragging trackers sets the order of the sidebar, and only of your own" do
    alice = users(:alice)
    red = connections(:alice_redacted)
    added = %i[orpheus gazellegames].map { alice.connections.create!(site: sites(_1), credential: "k", external_username: "a", external_user_id: "1") }
    ops, ggn = added
    assert_equal [ red, ops, ggn ], alice.connections.ordered.to_a, "a new tracker goes to the end, not in alphabetical order"
    bob = connections(:bob_redacted).tap { _1.update_column(:position, 5) }

    sign_in_as alice
    patch settings_tracker_order_path, params: { ids: [ ggn.id, bob.id, red.id ] }
    assert_response :no_content
    assert_equal [ ggn, red, ops ], alice.connections.ordered.to_a, "a tracker left out keeps its place after the others"
    assert_equal 5, bob.reload.position

    get dashboard_path
    assert_equal %w[GazelleGames Redacted Orpheus], css_select("nav[aria-label=Main] a.nav-link[href^='/trackers/'] span.flex-1").map { _1.text.strip }.uniq
  end

  test "choosing short tracker names shows the short codes, only to you" do
    sign_in_as users(:alice)
    patch settings_preferences_path, params: { user: { is_tracker_name_short: "1" } }
    get connection_path(connections(:alice_redacted))
    assert_select "nav[aria-label=Main] span.flex-1", text: "RED"
    assert_select "h1", text: "RED"

    sign_in_as users(:bob)
    get connection_path(connections(:bob_redacted))
    assert_select "h1", text: "Redacted"
  end

  test "on a tracker with a required ratio, buffer is what you can download before falling below it" do
    sign_in_as users(:alice)

    # Redacted's required ratio rises as alice downloads: 15 GiB uploaded lasts until 0.4, at 37.5 GiB
    # downloaded, minus the 6 GiB she has. Redacted itself shows 15 GiB / 0.65 - 6 GiB.
    get connection_path(connections(:alice_redacted))
    assert_select ".card", text: /\ABuffer/ do
      assert_select "span[title=?]", "#{33_822_867_456.to_fs(:delimited)} bytes"
      assert_select "p", text: "Until ratio watch."
      assert_select "span[title=?]", "#{18_336_206_532.to_fs(:delimited)} bytes"
    end
  end

  test "Test now leaves a tracker alone that was asked in the last 15 minutes" do
    sign_in_as users(:alice)
    connection = connections(:alice_redacted)
    connection.update!(polled_at: 2.minutes.ago)
    stub_tracker({}) do |requests|
      post settings_connection_poll_path(connection)
      assert_empty requests
    end
    assert_redirected_to settings_tracker_path(connection.site)
    assert_match "Try again later", flash[:notice]
  end

  test "on a tracker read with the admin's key, only admins can update now, alone or with all their trackers" do
    site = sites(:gazellegames).tap { _1.update!(availability: :everyone, key_owner: :instance, instance_credential: "adminkey") }
    owned = users(:admin).connections.create!(site:, is_key_owner: true, external_user_id: "24", external_username: "xFyrios", polled_at: 1.hour.ago)
    member = users(:alice).connections.create!(site:, profile_code: "abcde12345", external_user_id: "25", external_username: "a", polled_at: 1.hour.ago)
    profile = JSON.parse(file_fixture("gazellegames/user.json").read).tap { _1["response"]["personal"]["passkey"] = "redacted" }

    sign_in_as users(:alice)
    get connection_path(member)
    assert_select "button[aria-label='Update now']", count: 0
    stub_tracker({}) do |requests|
      post settings_connection_poll_path(member)
      assert_empty requests
    end
    post refresh_path
    assert_not enqueued_jobs.any? { _1["arguments"].to_s.include?(member.to_global_id.to_s) }, "updating all trackers waits for this one"

    sign_in_as users(:admin)
    assert_enqueued_with(job: PollConnectionJob, args: [ owned ]) { post refresh_path }
    get connection_path(owned)
    assert_select "button[aria-label='Update now']"
    stub_tracker({ "user" => [ 200, profile.to_json ] }) do |requests|
      post settings_connection_poll_path(owned)
      assert_equal 1, requests.size
    end
    assert_match "Numbers updated", flash[:notice]
    assert_equal 1000, owned.reload.latest_snapshot.bonus_points
  end
end
