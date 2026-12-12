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
#
# The restore is today's code, which reads `messages.group_message_content_id` (#1146): on an upgrade
# from a release before this one, CreateGroupMessageContents has not run yet, so its table and column
# are created here first (both idempotent, the migration finds them in place). Its index on messages,
# built concurrently, stays with it.
require_relative '20261210153427_create_group_message_contents'

class RestoreWhatsappGroupsAfterUpgrade < ActiveRecord::Migration[8.0]
  disable_ddl_transaction!

  def up
    CreateGroupMessageContents.new.create_contents
    # Read fresh: the migration before this one changed both tables in the same run, and the line above
    # may have added the column messages read.
    [Inbox, ContactInbox, Message, GroupMessageContent].each(&:reset_column_information)
    Whatsapp::Groups::UpgradeRestoreJob.perform_now
  end

  def down; end
end
