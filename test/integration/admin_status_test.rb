require "test_helper"

class AdminStatusTest < ActionDispatch::IntegrationTest
  setup do
    sign_in_as users(:admin)
    @site = sites(:redacted)
    @website = @site.status_targets.create!(kind: :website, url: "https://redacted.sh")
  end

  test "an admin tests a URL without saving it, then saves it and turns the check on" do
    get status_path
    assert_select "p", text: /No site is checked yet/

    with_answer(Net::HTTPOK.new("1.1", "200", "OK")) do |sent|
      post admin_site_status_test_path(@site, kind: "website"), params: { status_target: { url: "https://redacted.sh/ajax.php" } }
      assert_response :success
      assert_select "turbo-frame#status_target_#{@website.id} [role=status]", text: /Up · Answered 200/
      assert_equal [ "/ajax.php" ], sent.map(&:path)
    end
    assert_equal "https://redacted.sh", @website.reload.url
    assert_empty @website.checks, "a test records nothing"

    patch admin_site_status_target_path(@site, "website"), params: { status_target: { url: "https://redacted.sh/ajax.php" } }
    patch admin_site_status_target_path(@site, "website"), params: { status_target: { is_enabled: "true" } }
    assert_redirected_to settings_tracker_path(@site, anchor: "status-checks")
    assert_equal [ "https://redacted.sh/ajax.php", true ], @website.reload.then { [ _1.url, _1.is_enabled ] }

    get status_path
    assert_select "a", text: "Redacted"
  end

  test "a passkey in a URL is refused, before and after Test" do
    passkey_url = "https://flacsfor.me/#{"ab" * 16}/announce"
    post admin_site_status_test_path(@site, kind: "website"), params: { status_target: { url: passkey_url } }
    assert_response :unprocessable_entity
    assert_select "[role=alert]", text: /passkey/

    patch admin_site_status_target_path(@site, "website"), params: { status_target: { url: passkey_url } }
    assert_equal "https://redacted.sh", @website.reload.url
  end

  private
    def with_answer(response)
      resolver = Engines::Http.resolver
      Engines::Http.resolver = ->(_) { [ "93.184.216.34" ] }
      sent = []
      original = Net::HTTP.instance_method(:request)
      Net::HTTP.define_method(:request) { |request| sent << request; response }
      yield sent
    ensure
      Net::HTTP.define_method(:request, original)
      Engines::Http.resolver = resolver
    end
end
