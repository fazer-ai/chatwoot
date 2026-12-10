# Files a group message, delivered by any inbox whose number is in the group, into the group's one
# conversation in the account's system inbox (Whatsapp::Groups::Admission).
#
# The message is read as the account sees it: what any of the account's numbers wrote, this
# inbox's own phone included, is stored as sent, recording the number in `sent_via_inbox_id`
# (Admission#account_author). Media is fetched through this inbox, which delivered it and is
# connected.
module Whatsapp::BaileysHandlers::Concerns::GroupRelayHandler # rubocop:disable Metrics/ModuleLength
  extend ActiveSupport::Concern

  private

  # Nothing is filed for a group no number keeps, nor for what it sent before it was kept again.
  def file_group_message
    admission = Whatsapp::Groups::Admission.new(inbox: inbox, group_contact_inbox: @group_contact_inbox)
    @group_admission = admission
    admission.record_message!(sent_at: group_message_sent_at)
    return unless admission.filed? && admission.admits_history_at?(group_message_sent_at)

    relay_group_message(admission)
  end

  def group_message_sent_at
    seconds = baileys_extract_message_timestamp(@raw_message[:messageTimestamp]).to_i
    seconds.positive? ? Time.zone.at(seconds) : nil
  end

  def relay_group_message(admission)
    admission.with_lock(sent_at: group_message_sent_at) { file_relayed_message(admission) }
  ensure
    @filing_admission = nil
    @relayed_incoming = @sent_via_number = @replica_stamp = nil
  end

  # A group's file is fetched first, through the inbox that delivered it, and outside every
  # chat lock: a large one would hold the group's lock past its lease, and another member's
  # delivery or turning the group off could then run alongside the filing. Under the lock the
  # decision and the stored copy are checked again and the fetched file is only attached.
  #
  # Only for a group that is kept, or one this message is about to show here
  # (Whatsapp::Groups::AutoShow), and not for a message already stored, so a group that is off
  # downloads nothing and a photo two members deliver is fetched once in the usual order. A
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
    return group_auto_shown_by_this_message?(admission) unless admission&.filed?
    return false unless admission.admits_history_at?(group_message_sent_at)

    admission.stored_message(raw_message_id).nil? && !admission.shared_file?(raw_message_id)
  end

  # A group the account has never seen has no contact yet, so nothing can show it or have
  # hidden it: only the inbox's option counts.
  def group_auto_shown_by_this_message?(admission)
    return Whatsapp::Groups::AutoShow.new(admission).expected? if admission

    inbox.whatsapp_groups_auto_show && Whatsapp::Groups::Admission.handles_groups?(inbox)
  end

  def file_relayed_message(admission)
    return if admission.stored_message(raw_message_id)

    @filing_admission = admission
    sender = relayed_participant(admission)
    return if relayed_echo?(admission)
    return remove_group_reaction(sender) if reaction_removal?

    @conversation = relayed_reaction_conversation(admission) ||
                    (@replica_stamp.present? ? admission.echo_conversation(occurred_at: group_message_sent_at) : admission.group_conversation)
    track_group_member(@group_contact, sender) if sender
    build_and_save_message(conversation: @conversation, sender: sender, attach_media: should_attach_media?)
  end

  # Who the message is filed under, nil for one of the account's numbers, and which side wrote it.
  def relayed_participant(admission)
    sender = relayed_sender
    author = admission.account_author(sender, from_me: raw_from_me?)
    return replica_participant(admission, sender, author) if admission.replica?

    @relayed_incoming = author.nil?
    @sent_via_number = author
    sender if @relayed_incoming
  end

  # In a replica (Whatsapp::Groups::Replicas) the message keeps the direction this inbox's phone saw:
  # what another of the account's numbers wrote is incoming from its participant contact, stamped
  # with that number's inbox.
  def replica_participant(admission, sender, author)
    @relayed_incoming = !raw_from_me?
    @sent_via_number = nil
    @replica_stamp = admission.replica_author_stamp(author)
    sender
  end

  # Under an id the group's conversation reserved for an agent's send: the echo of a reply already
  # stored, whichever member's number it went out through and whichever member delivers the echo.
  # The id the send may not have stored yet is filled in.
  def relayed_echo?(admission)
    return false if admission.replica? && !raw_from_me?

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

  # A group message stored in the group's conversation, whichever member delivered it, for the
  # events that only name it by id (an edit, a revoke). Leaves @message alone when there is none,
  # so a caller that already found its own copy keeps it.
  def find_relayed_group_message(source_id)
    admission = group_admission_for_chat
    return unless admission&.filed?

    found = admission.stored_message(source_id)
    @message = found if found
  end

  # Whether the group this event is about is not kept: its edits and status updates name
  # messages nothing ever filed, and are dropped instead of retried.
  def hidden_group_chat?
    return false if @raw_message.dig(:key, :remoteJid).blank?
    return false unless jid_type == 'group'

    admission = group_admission_for_chat
    admission.nil? || !admission.filed?
  end

  # The first delivery through an inbox that has not recorded the group yet: decided as the
  # membership it is about to record, unsaved, so a kept group's file is still fetched before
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
