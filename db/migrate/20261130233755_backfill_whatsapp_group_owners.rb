# Groups become hidden by default with this release, and a group only files messages once an
# inbox owns it. Every group that already has conversations gets an owner here, so nothing an
# installation was already filing goes quiet on deploy (Whatsapp::Groups::OwnerBackfill).
class BackfillWhatsappGroupOwners < ActiveRecord::Migration[8.0]
  # The moment is recorded first: a worker from the previous release that opens a group's
  # thread while this runs, or until it stops, is caught at run time (OwnerBackfill.adopt).
  #
  # One transaction per group (OwnerBackfill#backfill) rather than one for the whole run, so a
  # large installation does not hold every group's locks until the last one is visited.
  disable_ddl_transaction!

  def up
    ContactInbox.reset_column_information
    Whatsapp::Groups::OwnerBackfill.record_cutover!
    Whatsapp::Groups::OwnerBackfill.new.perform
  end

  def down
    # The roles stay: the column that holds them goes with the schema migration's rollback.
  end
end
