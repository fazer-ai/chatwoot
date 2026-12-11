# Moves every WhatsApp group from the account's system inbox to one replica per inbox it is on in
# (#1127, checkpoint 3, #1134), and from now on every account files its groups in replicas. See
# Whatsapp::Groups::ReplicaMigration. An upgrade from an interim release (.156.1, .177.1) runs the
# restore migrations before this one, in the same deploy.
#
# Synchronous, like the restore: no group is left between two places for a job to pick up later, and a
# worker of the previous release, which does not know the replicas, never runs it. Outside a
# transaction: each group moves in a transaction of its own, and a run that left groups behind raises
# at the end, so the deploy stops where it is seen; running it again moves the groups left.
#
# The per-account switch of checkpoint 1 goes from the accounts' settings: replicas are no longer
# something an account turns on.
#
# `down` gives each group its system conversation back, with whatever the replicas received after
# the move (Whatsapp::Groups::ReplicaMigration::Rollback). The image of the previous release (.159)
# also runs on the migrated database without it: the system conversation keeps working there, and the
# replicas show as old group conversations that cannot be answered.
class MigrateWhatsappGroupsToReplicas < ActiveRecord::Migration[7.2]
  disable_ddl_transaction!

  def up
    [Conversation, Message, GroupMessageContent, WhatsappGroupReplicaMigration].each(&:reset_column_information)
    Account.where("settings ? 'whatsapp_group_replicas'")
           .update_all("settings = settings - 'whatsapp_group_replicas'") # rubocop:disable Rails/SkipsModelValidations
    Whatsapp::Groups::ReplicaMigration.new.perform
    # What a worker of the previous release files in a system conversation while this deploy rolls out.
    Whatsapp::Groups::ReplicaCatchUpJob.set(wait: 10.minutes).perform_later
  end

  def down
    Whatsapp::Groups::ReplicaMigration::Rollback.new.perform
  end
end
