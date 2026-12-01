# Files a group message delivered by an inbox that is not the group's owner into the owner's
# conversation (Whatsapp::Groups::Admission).
#
# The message is read as the owner sees it. What this inbox's own phone sent is, from the
# owner's side, a participant writing; what the owner's number wrote is the owner's own
# message, stored the way the owner's echo would store it. Media is fetched through this
# inbox, which delivered it and is connected, while the owner may not be.
module Whatsapp::BaileysHandlers::Concerns::GroupRelayHandler
  extend ActiveSupport::Concern

  private

  # Hidden until an inbox owns the group, and filed in the owner's conversation when that is
  # another inbox. True when this inbox is not the one to file the message here.
  def group_message_diverted?
    admission = Whatsapp::Groups::Admission.new(inbox: inbox, group_contact_inbox: @group_contact_inbox)
    admission.record_activity!
    return true unless admission.filed?
    return false unless admission.relayed?

    relay_group_message(admission)
    true
  end

  def relay_group_message(admission)
    admission.with_lock do
      next if admission.stored_message(raw_message_id)

      @filing_admission = admission
      sender = relayed_sender(admission)
      @relayed_incoming = !admission.owner_authored?(sender)
      sender = nil unless @relayed_incoming
      next remove_group_reaction(sender) if reaction_removal?

      @conversation = relayed_reaction_conversation(admission) || admission.owner_conversation
      add_group_member(@group_contact, sender) if sender
      build_and_save_message(conversation: @conversation, sender: sender, attach_media: should_attach_media?)
    end
  ensure
    @filing_admission = nil
    @relayed_incoming = nil
  end

  # The participant who wrote it, or this inbox's own number when its phone did.
  def relayed_sender(admission)
    return admission.delivering_number_contact unless incoming?

    resolve_group_sender_contact
    @sender_contact
  end

  def relayed_reaction_conversation(admission)
    return unless message_type == 'reaction'

    admission.stored_message(reaction_target_external_id)&.conversation
  end

  # A group message stored in the owner's conversation by another member inbox, for the
  # events that only name it by id (an edit, a revoke) and reach this inbox first.
  def find_relayed_group_message(source_id)
    admission = group_admission_for_chat
    return unless admission&.relayed?

    @message = admission.stored_message(source_id)
  end

  # Whether the group this event is about is hidden here: its edits and status updates name
  # messages nothing ever filed, and are dropped instead of retried.
  def hidden_group_chat?
    return false unless jid_type == 'group'

    admission = group_admission_for_chat
    admission.nil? || !admission.filed?
  end

  def group_admission_for_chat
    return unless jid_type == 'group'

    group_contact_inbox = inbox.contact_inboxes.find_by(source_id: @raw_message[:key][:remoteJid].split('@').first)
    return if group_contact_inbox.nil?

    Whatsapp::Groups::Admission.new(inbox: inbox, group_contact_inbox: group_contact_inbox)
  end
end
