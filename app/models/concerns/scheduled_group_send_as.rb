# A message scheduled in a WhatsApp group's conversation names, when it is scheduled, the number it
# will leave through (`sent_via_inbox_id`), the way the composer's pick does for a message sent now
# (#1050). It is held to the same rule (Whatsapp::Groups::SendAs.allowed?) for its author when it is
# scheduled or changed, for whoever else changes it, and again when it is sent (ScheduledMessages::SendScheduledMessageJob), since the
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

  # A conversation kept in the system inbox, whether groups are switched on or not: with them off,
  # nothing scheduled there goes out (Whatsapp::Groups::SendAs.allowed? refuses it).
  def system_inbox_thread? = Whatsapp::Groups::SystemInbox.system?(conversation&.inbox)

  # Whether `user` may change it, asked before anything about it changes (its attachment, its next
  # occurrence): in a group's conversation in the system inbox, its author or someone with access to
  # the number it leaves through, since what is changed goes out through that number.
  def editable_by?(user)
    return true unless system_inbox_thread? && sent_via_inbox_id.present?
    return true if !user.is_a?(User) || user == author

    Whatsapp::Groups::SendAs.allowed?(actor: user, conversation: conversation, inbox: named_sending_inbox)
  end

  # Whether `user` may cancel it: in a group's conversation in the system inbox, its author, an
  # administrator of the account, or someone with access to the number it names. Unlike an edit, it
  # does not ask whether the number can still send, nor whether its inbox still exists: a schedule
  # whose group was turned off, whose number left the group or whose inbox was deleted has to stay
  # cancellable, or a series would go on failing (#1064).
  def cancellable_by?(user)
    return true unless system_inbox_thread? && sent_via_inbox_id.present?
    return true if !user.is_a?(User) || user == author
    return true if user.account_users.find_by(account_id: account_id)&.administrator?

    user.inboxes.where(account_id: account_id).exists?(id: sent_via_inbox_id)
  end

  # Whether the number it names can still send it for its author, read now.
  def group_send_as_allowed_now?
    actor = author if author.is_a?(User)
    Whatsapp::Groups::SendAs.allowed?(actor: actor, conversation: conversation, inbox: named_sending_inbox)
  end

  def named_sending_inbox
    Inbox.find_by(id: sent_via_inbox_id, account_id: account_id, whatsapp_groups_system: false) if sent_via_inbox_id.present?
  end

  private

  def check_group_send_as?
    return false unless scheduled_to_send? && group_thread?
    return false if created_by_recurrence?

    new_record? || will_save_change_to_sent_via_inbox_id? || will_save_change_to_status? || edited_by_user?
  end

  def edited_by_user? = Current.user.is_a?(User) && changed?

  def created_by_recurrence?
    new_record? && respond_to?(:recurring_scheduled_message_id) && recurring_scheduled_message_id.present?
  end

  def group_send_as_allowed
    return if group_send_as_allowed_now? && editor_allowed?

    errors.add(:base, I18n.t('errors.whatsapp.send_as_not_allowed'))
  end

  # Whoever changes a scheduled message decides what goes out through its number, so an edit by
  # someone other than its author is held to their own access to that number too.
  def editor_allowed? = new_record? || editable_by?(Current.user)
end
