# MyAnonamouse support is gone, so nothing may be left that names it. This deletes the tracker's site
# row and everything that belongs to it, including every member's saved connection (and the encrypted
# credential on it) and the history snapshots. It can't be undone: back up before upgrading, and stop
# every app process first (a normal container restart does, since db:prepare runs before the server).
#
# The 'myanonamouse' value of the site_engine enum and the 'session_cookie' value of the
# site_credential_kind enum stay in the database, now unused, because Postgres can't drop an enum value.
# snapshots.ratio stays a plain numeric.
#
# Raw SQL by slug, since the models no longer know the tracker. Safe to run again: with no such site it
# does nothing. Foreign keys, from db/structure.sql:
#   ON DELETE CASCADE   connections -> snapshots, cross_seed_snapshots
#                       sites -> status_targets (-> status_checks, status_incidents, status_alerts),
#                                pending_connections, site_grants
#   ON DELETE RESTRICT  sites <- connections, invites   (so these are dealt with before the site goes)
#   no foreign key      pinned_comparisons.connection_ids (an array of connection ids)
class RemoveMyanonamouseData < ActiveRecord::Migration[8.1]
  SITE = "(SELECT id FROM sites WHERE slug = 'myanonamouse')"
  CONNECTIONS = "(SELECT id FROM connections WHERE site_id IN #{SITE})"
  # The ids of a pinned comparison without the tracker's connections, in their order.
  KEPT_IDS = <<~SQL.squish
    ARRAY(SELECT id FROM unnest(%s.connection_ids) WITH ORDINALITY AS ids(id, n)
          WHERE id NOT IN #{CONNECTIONS} ORDER BY n)
  SQL

  def up
    # Locks the site row for update, which every row that points at the site (a connection, invite, grant,
    # pending connection or status target) needs a share lock on to be inserted. An old process that is
    # still running waits here, then fails on the missing site, instead of adding a row between the steps
    # below. Pinned comparisons have no foreign key, so they get their own table lock.
    return unless select_value("SELECT id FROM sites WHERE slug = 'myanonamouse' FOR UPDATE")
    execute "LOCK TABLE pinned_comparisons IN SHARE ROW EXCLUSIVE MODE"

    # A pinned comparison keeps its other trackers: only this tracker's connection ids come out of the
    # array. A comparison of one tracker is a valid one (the pin button takes any number from one up), so
    # only one left with none is deleted. So is one that is left the same as another the user already has,
    # as the unique index would refuse two. An untouched pin is always kept over a stripped one; among
    # stripped duplicates the lowest id is kept.
    execute <<~SQL
      WITH cleaned AS (
        SELECT pin.id, pin.user_id, pin.stat, pin.range, pin.is_per_interval,
               #{format(KEPT_IDS, 'pin')} AS ids,
               pin.connection_ids && ARRAY#{CONNECTIONS} AS touched
        FROM pinned_comparisons pin
      )
      DELETE FROM pinned_comparisons WHERE id IN (
        SELECT cleaned.id FROM cleaned
        WHERE cleaned.touched AND (
          cardinality(cleaned.ids) = 0 OR EXISTS (
            SELECT 1 FROM cleaned other
            WHERE other.id <> cleaned.id AND other.user_id = cleaned.user_id AND other.stat = cleaned.stat
              AND other.range = cleaned.range AND other.is_per_interval = cleaned.is_per_interval
              AND other.ids = cleaned.ids AND (NOT other.touched OR other.id < cleaned.id)))
      )
    SQL
    execute <<~SQL
      UPDATE pinned_comparisons SET connection_ids = #{format(KEPT_IDS, 'pinned_comparisons')}, updated_at = now()
      WHERE connection_ids && ARRAY#{CONNECTIONS}
    SQL

    # Revoke rather than delete, so the users who joined with one keep their invite. Without a site an
    # invite would work for any tracker, which is why it is revoked in the same statement.
    execute <<~SQL
      UPDATE invites SET site_id = NULL, revoked_at = COALESCE(revoked_at, now()), updated_at = now()
      WHERE site_id IN #{SITE}
    SQL

    execute "DELETE FROM connections WHERE site_id IN #{SITE}"
    execute "DELETE FROM sites WHERE slug = 'myanonamouse'"
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "The MyAnonamouse sites, connections and snapshots are deleted for good"
  end
end
