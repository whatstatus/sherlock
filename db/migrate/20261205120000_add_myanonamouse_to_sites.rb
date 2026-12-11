# ALTER TYPE ... ADD VALUE can't be used in the same transaction as its new value, like the other engine
# migrations. Making snapshots.ratio a plain numeric (a MyAnonamouse member with next to no download has a
# ratio in the hundreds of millions) takes an exclusive lock on snapshots, and may rewrite the table while
# it holds it (Postgres can skip the rewrite when a numeric limit is only loosened; not measured here). It
# blocks polls and page loads for as long as that takes, so run it when the instance is quiet.
class AddMyanonamouseToSites < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    execute "ALTER TYPE site_engine ADD VALUE IF NOT EXISTS 'myanonamouse'"
    execute "ALTER TYPE site_credential_kind ADD VALUE IF NOT EXISTS 'session_cookie'"
    change_column :snapshots, :ratio, :decimal
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Postgres can't drop an enum value"
  end
end
