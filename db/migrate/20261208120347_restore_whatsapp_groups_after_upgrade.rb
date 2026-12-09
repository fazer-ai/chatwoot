# Keeps the WhatsApp groups an installation was using across the move to one conversation per
# group (#1050, #1083): each is turned on where it was in use, as the Groups tab switch does, and
# the history the real inboxes held for it moves into its one conversation (Whatsapp::Groups::UpgradeRestore).
# For every installation: one that already ran AddWhatsappGroupsSystemInbox before it carried the
# groups over still has the group conversations in the real inboxes to go by, and one that never
# used groups has nothing to do.
#
# Synchronous, so no group is left on without being kept between this migration and a job, and a
# worker of the previous release, which does not have the class, never picks it up. Outside a
# transaction: each group is restored in a transaction of its own, under its lock. A group that fails is rolled back
# whole and the migration fails at the end, after the others, so the deploy stops where it is seen.
# Running it again picks up the groups left.
class RestoreWhatsappGroupsAfterUpgrade < ActiveRecord::Migration[8.0]
  disable_ddl_transaction!

  def up
    # Read fresh: the migration before this one changed both tables in the same run.
    [Inbox, ContactInbox].each(&:reset_column_information)
    Whatsapp::Groups::UpgradeRestoreJob.perform_now
  end

  def down; end
end
