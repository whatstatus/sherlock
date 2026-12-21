require "test_helper"
require Rails.root.join("db/migrate/20261221180000_remove_myanonamouse_data")

# Data left behind by a tracker whose support was removed, on an install that ran the migration that added
# it. The tracker's site is made with raw SQL, as the models no longer know its engine.
class RemoveTrackerDataMigrationTest < ActiveSupport::TestCase
  SLUG = "myanonamouse"

  setup do
    @admin, @alice, @bob, @newbie = users(:admin), users(:alice), users(:bob), users(:newbie)
    @red, @orpheus = sites(:redacted), sites(:orpheus)
    @site = insert("sites", select_one("SELECT * FROM sites WHERE id = #{@red.id}").except("id").merge(
      "slug" => SLUG, "name" => "Gone", "short_name" => "GONE", "engine" => SLUG, "credential_kind" => "session_cookie"))

    @admin_cookie = add_connection(@admin, @site, credential: "cookie-secret")
    @member_script = add_connection(@alice, @site)
    @alice_red = connections(:alice_redacted).id
    @alice_orpheus = add_connection(@alice, @orpheus.id)
    @admin_red = add_connection(@admin, @red.id)
    @gone_connections = [ @admin_cookie, @member_script ]

    [ @admin_cookie, @member_script, @alice_red, @admin_red ].each do |id|
      2.times { |n| insert("snapshots", "connection_id" => id, "uploaded" => 10 + n, "downloaded" => 5) }
      insert("cross_seed_snapshots", "connection_id" => id, "torrents" => 3, "size" => 3, "uploaded" => 3,
        "cross_seeded" => 1, "cross_seeded_size" => 1, "cross_seeded_uploaded" => 1)
    end
    [ @site, @red.id ].each do |site|
      insert("site_grants", "user_id" => @bob.id, "site_id" => site)
      insert("pending_connections", "user_id" => @newbie.id, "site_id" => site)
      target = insert("status_targets", "site_id" => site, "kind" => "website")
      2.times { insert("status_checks", "status_target_id" => target, "checked_at" => Time.current, "result" => "up") }
    end

    @used_invite = insert("invites", "code" => "gone-used-invite-0000000", "created_by_user_id" => @admin.id,
      "uses" => 2, "max_uses" => 5, "site_id" => @site)
    @red_invite = insert("invites", "code" => "red-invite-0000000000", "created_by_user_id" => @admin.id,
      "uses" => 0, "max_uses" => 5, "site_id" => @red.id)
    db.execute "UPDATE users SET invite_id = #{@used_invite} WHERE id = #{@newbie.id}"

    @pins = {
      only_tracker: pin(@admin, "uploaded", "month", [ @admin_cookie ]),
      one_and_one: pin(@admin, "downloaded", "week", [ @admin_red, @admin_cookie ]),
      two_and_one: pin(@alice, "downloaded", "week", [ @alice_red, @alice_orpheus, @member_script ]),
      other_only: pin(@admin, "ratio", "week", [ @admin_red ]),
      copy_of_other: pin(@admin, "ratio", "week", [ @admin_red, @admin_cookie ])
    }
  end

  test "removes the tracker and what belongs to it, and leaves everything else as it was" do
    others = rows_of_other_trackers
    assert_equal 2, count("connections WHERE site_id = #{@site}")

    migrate

    assert_equal 0, count("sites WHERE slug = '#{SLUG}'")
    assert_equal 0, count("connections WHERE id IN (#{@gone_connections.join(',')})")
    assert_equal 0, count("snapshots WHERE connection_id IN (#{@gone_connections.join(',')})")
    assert_equal 0, count("cross_seed_snapshots WHERE connection_id IN (#{@gone_connections.join(',')})")
    assert_equal 0, count("site_grants WHERE site_id = #{@site}")
    assert_equal 0, count("pending_connections WHERE site_id = #{@site}")
    assert_equal 0, count("status_targets WHERE site_id = #{@site}")
    assert_equal 0, count("status_checks WHERE status_target_id NOT IN (SELECT id FROM status_targets)")
    assert_equal others, rows_of_other_trackers
  end

  test "a pinned comparison keeps its other trackers, and goes only when none or a copy of another is left" do
    migrate

    assert_nil pinned(:only_tracker), "none left"
    assert_equal [ @admin_red ], pinned(:one_and_one), "one tracker is a valid comparison"
    assert_equal [ @alice_red, @alice_orpheus ].sort, pinned(:two_and_one)
    assert_equal [ @admin_red ], pinned(:other_only)
    assert_nil pinned(:copy_of_other), "the same as the one the user already has"
    assert_equal [ @alice_red ], PinnedComparison.find_by!(user: @alice, stat: "uploaded").connection_ids, "a fixture is as it was"
  end

  test "an invite for the tracker is revoked and detached, and the user who joined with it keeps it" do
    migrate

    assert_nil db.select_value("SELECT site_id FROM invites WHERE id = #{@used_invite}")
    assert db.select_value("SELECT revoked_at FROM invites WHERE id = #{@used_invite}")
    assert_equal 2, db.select_value("SELECT uses FROM invites WHERE id = #{@used_invite}")
    assert_equal @used_invite, db.select_value("SELECT invite_id FROM users WHERE id = #{@newbie.id}")
    assert_equal @red.id, db.select_value("SELECT site_id FROM invites WHERE id = #{@red_invite}")
    assert_nil db.select_value("SELECT revoked_at FROM invites WHERE id = #{@red_invite}")
  end

  test "running it again does nothing, and it can't be undone" do
    migrate
    after = rows_of_other_trackers.merge(pins: db.select_rows("SELECT * FROM pinned_comparisons ORDER BY id"))

    migrate

    assert_equal after, rows_of_other_trackers.merge(pins: db.select_rows("SELECT * FROM pinned_comparisons ORDER BY id"))
    assert_raises(ActiveRecord::IrreversibleMigration) { RemoveMyanonamouseData.new.down }
  end

  private
    def migrate
      migration = RemoveMyanonamouseData.new
      migration.suppress_messages { migration.up }
    end

    # Every row that doesn't belong to the tracker, whole, so a change to any of them shows.
    def rows_of_other_trackers
      gone = @gone_connections.join(",")
      {
        sites: "sites WHERE id <> #{@site}",
        connections: "connections WHERE site_id <> #{@site}",
        snapshots: "snapshots WHERE connection_id NOT IN (#{gone})",
        cross_seed_snapshots: "cross_seed_snapshots WHERE connection_id NOT IN (#{gone})",
        site_grants: "site_grants WHERE site_id <> #{@site}",
        pending_connections: "pending_connections WHERE site_id <> #{@site}",
        status_targets: "status_targets WHERE site_id <> #{@site}",
        status_checks: "status_checks WHERE status_target_id NOT IN (SELECT id FROM status_targets WHERE site_id = #{@site})",
        invites: "invites WHERE id <> #{@used_invite}",
        users: "users",
        untouched_pins: "pinned_comparisons WHERE id NOT IN (#{@pins.values_at(:only_tracker, :one_and_one, :two_and_one, :copy_of_other).join(",")})"
      }.transform_values { db.select_rows("SELECT * FROM #{_1} ORDER BY id") }
    end

    def pin(user, stat, range, ids)
      insert("pinned_comparisons", "user_id" => user.id, "stat" => stat, "range" => range, "is_per_interval" => false,
        "connection_ids" => "{#{ids.sort.join(',')}}")
    end

    def pinned(name)
      PinnedComparison.find_by(id: @pins.fetch(name))&.connection_ids
    end

    def add_connection(user, site, credential: nil)
      insert("connections", "user_id" => user.id, "site_id" => site, "external_username" => "u#{user.id}",
        "external_user_id" => user.id.to_s, "credential" => credential)
    end

    def insert(table, row)
      row = { "created_at" => Time.current, "updated_at" => Time.current }.merge(row)
      cols = row.keys.map { db.quote_column_name(_1) }.join(", ")
      db.select_value("INSERT INTO #{table} (#{cols}) VALUES (#{row.values.map { db.quote(_1) }.join(', ')}) RETURNING id")
    end

    def select_one(sql) = db.select_one(sql)
    def count(from) = db.select_value("SELECT count(*) FROM #{from}")
    def db = ActiveRecord::Base.connection
end
