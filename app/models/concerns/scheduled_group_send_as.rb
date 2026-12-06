# A message scheduled in a WhatsApp group's conversation names, when it is scheduled, the number it
# will leave through (`sent_via_inbox_id`), the way the composer's pick does for a message sent now
# (#1050). It is held to the same rule (Whatsapp::Groups::SendAs.allowed?) for its author when it is
# scheduled, and again when it is sent (ScheduledMessages::SendScheduledMessageJob), since the
# number may have left the group, or the author lost access to it, in between.
#
# A record a recurrence creates on its own is not checked here: its series was, and the send checks
# it again, failing it with the reason rather than ending the series without a word.
module ScheduledGroupSendAs
  extend ActiveSupport::Concern

  included do
    belongs_to :sent_via_inbox, class_name: 'Inbox', optional: true
    validate :group_send_as_allowed, if: :check_group_send_as?
  end

  def group_thread? = Whatsapp::Groups::SendAs.group_thread?(conversation)

  # Whether the number it names can still send it for its author, read now.
  def group_send_as_allowed_now?
    actor = author if author.is_a?(User)
    inbox = Inbox.find_by(id: sent_via_inbox_id, account_id: account_id, whatsapp_groups_system: false) if sent_via_inbox_id.present?
    Whatsapp::Groups::SendAs.allowed?(actor: actor, conversation: conversation, inbox: inbox)
  end

  private

  def check_group_send_as?
    return false unless scheduled_to_send? && group_thread?
    return false if created_by_recurrence?

    new_record? || will_save_change_to_sent_via_inbox_id? || will_save_change_to_status?
  end

  def created_by_recurrence?
    new_record? && respond_to?(:recurring_scheduled_message_id) && recurring_scheduled_message_id.present?
  end

  def group_send_as_allowed
    return if group_send_as_allowed_now?

    errors.add(:base, I18n.t('errors.whatsapp.send_as_not_allowed'))
  end
end
