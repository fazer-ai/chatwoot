# == Schema Information
#
# Table name: whatsapp_group_replica_migrations
#
#  id                        :bigint           not null, primary key
#  migrated_at               :datetime         not null
#  replica_conversation_ids  :bigint           default([]), not null, is an Array
#  system_conversation_ids   :bigint           default([]), not null, is an Array
#  created_at                :datetime         not null
#  updated_at                :datetime         not null
#  account_id                :bigint           not null
#  copied_through_message_id :bigint
#  group_contact_id          :bigint           not null
#
# Indexes
#
#  index_whatsapp_group_replica_migrations_on_account_id        (account_id)
#  index_whatsapp_group_replica_migrations_on_group_contact_id  (group_contact_id) UNIQUE
#
# One WhatsApp group moved from the account's system inbox to its replicas (#1134). See
# CreateWhatsappGroupReplicaMigrations and Whatsapp::Groups::ReplicaMigration.
class WhatsappGroupReplicaMigration < ApplicationRecord
  belongs_to :account
  belongs_to :group_contact, class_name: 'Contact'

  # Whether the table exists. Asked of the database until it does: the restore migrations that run before
  # it on an upgrade from an interim release read the replicas' rules too. Once true it stays true, since
  # only the table's own migration drops it.
  def self.ready?
    @ready ||= connection.data_source_exists?(table_name)
  end

  # The ids of the groups moved, as a subquery, or an empty list before the table exists (a subquery
  # would name a table that is not there).
  def self.group_ids
    ready? ? select(:group_contact_id) : []
  end
end
