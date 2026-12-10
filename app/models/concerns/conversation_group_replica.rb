# A WhatsApp group's replica (Whatsapp::Groups::Replicas, #1128) says so on its conversation, for
# good: `additional_attributes.whatsapp_group_replica`. It is what tells it apart, later and with the
# switch off, from a group thread a real inbox kept before groups moved to the system inbox, which
# the upgrade's restore (Whatsapp::Groups::UpgradeRestore) merges.
module ConversationGroupReplica
  extend ActiveSupport::Concern

  MARKER = 'whatsapp_group_replica'.freeze

  included do
    before_create :mark_group_replica
    scope :group_replicas, -> { where("conversations.additional_attributes ->> '#{MARKER}' = 'true'") }
  end

  private

  def mark_group_replica
    return unless Whatsapp::Groups::Replicas.conversation?(self)

    self.additional_attributes = additional_attributes.to_h.merge(MARKER => true)
  end
end
