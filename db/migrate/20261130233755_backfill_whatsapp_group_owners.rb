# Groups become hidden by default with this release, and a group only files messages once an
# inbox owns it. Every group that already has conversations gets an owner here, so nothing an
# installation was already filing goes quiet on deploy (Whatsapp::Groups::OwnerBackfill).
class BackfillWhatsappGroupOwners < ActiveRecord::Migration[8.0]
  def up
    ContactInbox.reset_column_information
    Whatsapp::Groups::OwnerBackfill.new.perform
  end

  def down
    # The roles stay: the column that holds them goes with the schema migration's rollback.
  end
end
