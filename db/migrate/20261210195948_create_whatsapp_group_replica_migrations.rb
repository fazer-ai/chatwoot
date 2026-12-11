# What moving each WhatsApp group from the account's system inbox to its replicas (#1127, checkpoint 3,
# #1134) created: one row per group, read by the rollback (MigrateWhatsappGroupsToReplicas#down) and by
# Whatsapp::Groups::Replicas, for which a group with a row here files in replicas although it keeps its
# system-inbox row. Dropped one release after the system inbox goes (checkpoint 4).
class CreateWhatsappGroupReplicaMigrations < ActiveRecord::Migration[7.2]
  def change
    create_table :whatsapp_group_replica_migrations do |t|
      t.bigint :account_id, null: false
      t.bigint :group_contact_id, null: false
      # The group's conversations in the system inbox, kept untouched, and the replicas made from them.
      t.bigint :system_conversation_ids, array: true, null: false, default: []
      t.bigint :replica_conversation_ids, array: true, null: false, default: []
      # The last system-inbox message copied into the replicas, so a later pass copies only what came after
      # (a delivery an older worker filed there during the deploy).
      t.bigint :copied_through_message_id
      t.datetime :migrated_at, null: false
      t.timestamps
    end
    add_index :whatsapp_group_replica_migrations, :group_contact_id, unique: true
    add_index :whatsapp_group_replica_migrations, :account_id
  end
end
