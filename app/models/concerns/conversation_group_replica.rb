# A WhatsApp group's replica (Whatsapp::Groups::Replicas, #1128) says so on its conversation, for
# good: `additional_attributes.whatsapp_group_replica`. It is what tells it apart, later and with the
# switch off, from a group thread a real inbox kept before groups moved to the system inbox, which
# the upgrade's restore (Whatsapp::Groups::UpgradeRestore) merges.
module ConversationGroupReplica
  extend ActiveSupport::Concern

  MARKER = 'whatsapp_group_replica'.freeze
  # A replica opened by another of the account's numbers speaking (Whatsapp::Groups::Replicas::
  # ACCOUNT_AUTHOR): nobody outside the account is waiting, and no conversation rule fires for it.
  ECHO_OPENED = 'whatsapp_group_echo_opened'.freeze

  included do
    # The state of the group's other replicas in a consolidated conversation list
    # (Whatsapp::Groups::Consolidation), set by the list on the entry it keeps.
    attr_accessor :group_entry

    before_create :mark_group_replica
    after_create :clear_echo_wait, if: :opened_by_account_echo?
    scope :group_replicas, -> { where("conversations.additional_attributes ->> '#{MARKER}' = 'true'") }
    # Every conversation but those of the WhatsApp groups system inbox (Whatsapp::Groups::SystemInbox),
    # which since checkpoint 4 (#1138) nobody sees: the groups moved to replicas (#1134) and their old
    # conversations are only kept for a rollback. Account#conversations reads through it.
    scope :outside_group_system_inbox, -> { where.not(inbox_id: Inbox.where(whatsapp_groups_system: true).select(:id)) }
  end

  # Runs the block with the conversations it opens marked as opened by an account echo.
  def self.opening_for_echo
    previous = Thread.current[ECHO_OPENED]
    Thread.current[ECHO_OPENED] = true
    yield
  ensure
    Thread.current[ECHO_OPENED] = previous
  end

  # A group message's file is stored on one replica's row and is the file of them all.
  def attachments
    group_type_group? ? Attachment.shown_in(Conversation.where(id: id)) : super
  end

  def opened_by_account_echo?
    additional_attributes.to_h[ECHO_OPENED] == true
  end

  private

  def mark_group_replica
    return unless Whatsapp::Groups::Replicas.conversation?(self)

    marks = { MARKER => true }
    marks[ECHO_OPENED] = true if Thread.current[ECHO_OPENED]
    self.additional_attributes = additional_attributes.to_h.merge(marks)
  end

  # After Conversation#ensure_waiting_since, which every new conversation runs.
  def clear_echo_wait
    update_column(:waiting_since, nil) # rubocop:disable Rails/SkipsModelValidations
  end
end
