# Files a group message delivered by an inbox that is not the group's owner into the owner's
# conversation (Whatsapp::Groups::Admission).
#
# The message is read as the account sees it: what any of the account's numbers wrote, this
# inbox's own phone included, is stored as sent, recording the number in `sent_via_inbox_id`
# when it is not the owner's (Admission#account_author). Media is fetched through this inbox,
# which delivered it and is connected, while the owner may not be.
module Whatsapp::BaileysHandlers::Concerns::GroupRelayHandler
  extend ActiveSupport::Concern

  private

  # Hidden until an inbox owns the group, and filed in the owner's conversation when that is
  # another inbox. True when this inbox is not the one to file the message here.
  def group_message_diverted?
    admission = Whatsapp::Groups::Admission.new(inbox: inbox, group_contact_inbox: @group_contact_inbox)
    @group_admission = admission
    admission.record_message!(sent_at: group_message_sent_at)
    return true unless admission.filed?
    # Sent while the group was hidden, and delivered or replayed only after it was shown.
    return true unless admission.admits_history_at?(group_message_sent_at)
    # The owner's own delivery asks here; a relay asks under the owner's lock (file_relayed_message).
    return admission.filed_in_retired_thread?(raw_message_id) unless admission.relayed?

    relay_group_message(admission)
    true
  end

  def group_message_sent_at
    seconds = baileys_extract_message_timestamp(@raw_message[:messageTimestamp]).to_i
    seconds.positive? ? Time.zone.at(seconds) : nil
  end

  def relay_group_message(admission)
    admission.with_lock(sent_at: group_message_sent_at) { file_relayed_message(admission) }
  ensure
    @filing_admission = nil
    @relayed_incoming = @sent_via_number = nil
  end

  # A group's file is fetched first, through the inbox that delivered it, and outside every
  # chat lock: a large one would hold the owner's lock past its lease, and a member's relay,
  # the owner's own delivery or a hide could then run alongside the filing. Under the lock the
  # owner and the stored copy are checked again and the fetched file is only attached.
  #
  # Only for a group filed here or through here, or one this message is about to show here
  # (Whatsapp::Groups::AutoShow), and not for a message already stored, so a hidden group
  # downloads nothing and a photo both inboxes deliver is fetched once in the usual order. A
  # failure is kept and read as the download failing. Set even when nothing is fetched: a
  # group message never downloads under the lock.
  def prefetch_group_media
    @group_media = {}
    return unless should_attach_media? && group_media_wanted?

    @group_media = { file: download_attachment_file }
  rescue Down::Error => e
    @group_media = { error: e }
  end

  def group_media_wanted?
    return false if find_message_by_source_id(raw_message_id)

    admission = group_admission_for_chat || first_delivery_admission
    return group_shown_by_this_message?(admission) unless admission&.filed?
    return false unless admission.admits_history_at?(group_message_sent_at)

    admission.stored_message(raw_message_id).nil?
  end

  # A group the account has never seen has no contact yet, so nothing can show it or have
  # hidden it: only the inbox's option counts.
  def group_shown_by_this_message?(admission)
    return Whatsapp::Groups::AutoShow.new(admission).expected? if admission

    inbox.whatsapp_groups_auto_show && Whatsapp::Groups::Admission.handles_groups?(inbox)
  end

  def file_relayed_message(admission)
    return if admission.stored_message(raw_message_id)
    # Asked again under the owner's lock: the owner may have changed while this waited for it.
    return if admission.filed_in_retired_thread?(raw_message_id)

    @filing_admission = admission
    sender = relayed_participant(admission)
    return if relayed_echo?(admission)
    return remove_group_reaction(sender) if reaction_removal?

    @conversation = relayed_reaction_conversation(admission) || admission.owner_conversation
    track_group_member(@group_contact, sender) if sender
    build_and_save_message(conversation: @conversation, sender: sender, attach_media: should_attach_media?)
  end

  # Who the message is filed under, nil for one of the account's numbers, and which side wrote it.
  def relayed_participant(admission)
    sender = relayed_sender
    author = admission.account_author(sender, from_me: raw_from_me?)
    @relayed_incoming = author.nil?
    @sent_via_number = admission.sent_via_for(author)
    sender if @relayed_incoming
  end

  # Under an id the owner's conversation reserved for an agent's send: the echo of a reply this
  # side already holds, whichever member's number it went out through (the owner's, or one it
  # was sent as, Whatsapp::Groups::SendAs). The id the send may not have stored yet is filled in.
  def relayed_echo?(admission)
    reserved = admission.reserved_message(raw_message_id)
    return false if reserved.nil?

    confirm_source_id(reserved) if reserved.source_id.blank?
    true
  end

  # The participant who wrote it, nil when this inbox's own phone did.
  def relayed_sender
    return if raw_from_me?

    resolve_group_sender_contact
    @sender_contact
  end

  def relayed_reaction_conversation(admission)
    return unless message_type == 'reaction'

    admission.stored_message(reaction_target_external_id)&.conversation
  end

  # A group message stored in the owner's conversation by another member inbox, for the
  # events that only name it by id (an edit, a revoke) and reach this inbox first.
  # Leaves @message alone when there is none, so a caller that already found its own copy
  # keeps it.
  def find_relayed_group_message(source_id)
    admission = group_admission_for_chat
    return unless admission&.relayed?

    found = admission.stored_message(source_id)
    @message = found if found
  end

  # Whether the group this event is about is hidden here: its edits and status updates name
  # messages nothing ever filed, and are dropped instead of retried.
  def hidden_group_chat?
    return false if @raw_message.dig(:key, :remoteJid).blank?
    return false unless jid_type == 'group'

    admission = group_admission_for_chat
    admission.nil? || !admission.filed?
  end

  # The first delivery through an inbox that has not recorded the group yet: decided as the
  # membership it is about to record, unsaved, so an owned group's file is still fetched before
  # the lock. Nil for a group the account does not know.
  def first_delivery_admission
    jid = @raw_message.dig(:key, :remoteJid)
    return if jid.blank? || jid_type != 'group'

    group_contact = inbox.account.contacts.find_by(identifier: jid)
    return if group_contact.nil?

    membership = ContactInbox.new(contact: group_contact, inbox: inbox, source_id: jid.split('@').first)
    Whatsapp::Groups::Admission.new(inbox: inbox, group_contact_inbox: membership)
  end

  # Only for a key that names its chat: a receipt can carry the message id alone.
  def group_admission_for_chat
    return if @raw_message.dig(:key, :remoteJid).blank?
    return unless jid_type == 'group'

    group_contact_inbox = inbox.contact_inboxes.find_by(source_id: @raw_message[:key][:remoteJid].split('@').first)
    return if group_contact_inbox.nil?

    Whatsapp::Groups::Admission.new(inbox: inbox, group_contact_inbox: group_contact_inbox)
  end
end
