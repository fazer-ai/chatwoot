class Contacts::SyncGroupService
  pattr_initialize [:contact!, { soft: false, channel: nil }]

  def perform
    validate_group_contact!

    channel = self.channel || contact.group_channel
    raise ActionController::BadRequest, I18n.t('contacts.sync_group.no_supported_inbox') unless syncable?(channel)

    conversation = owner_serialized { find_or_create_sync_conversation(channel) }
    raise ActionController::BadRequest, I18n.t('contacts.sync_group.no_supported_inbox') if conversation.blank?

    # A provider that skipped the sync, because the group stopped being this inbox's while it
    # was fetching, answers false or nil: nothing is announced for a roster nobody applied.
    return contact.reload unless channel.sync_group(conversation, soft: soft)

    contact.reload
    dispatch_group_synced_event
    contact
  end

  private

  # Answering the method is not the same as being able to carry it out. An inbox on the
  # session layer that takes group conversations and answers no group commands responds
  # to `sync_group` and then returns without syncing, so without this the endpoint would
  # build a conversation, dispatch CONTACT_GROUP_SYNCED and report success over a roster
  # nobody read.
  #
  # Reported as the inbox not supporting group sync, which is what it is, and which is
  # what this refusal already says for a channel that has no such method at all.
  #
  # Asked only of the providers the split applies to. A legacy provider's own service
  # decides for itself whether it can sync, and reading the descriptor's capability list
  # for one would newly refuse this endpoint whenever the installation-wide groups switch
  # is off -- a reach this change has no business extending.
  def syncable?(channel)
    return false if channel.blank? || !channel.respond_to?(:sync_group)
    return true unless Whatsapp::Session::Registry.session_backed?(channel)

    Whatsapp::Session::Registry.capabilities_for(channel).include?('group_management')
  end

  # Under the owner's chat lock, which hiding the group and moving its owner take too, so a
  # thread is never opened for a group that stopped being filed here a moment earlier. The
  # decision is read again once the lock is held.
  def owner_serialized(&)
    owner = Whatsapp::Groups::Admission.filing_owner(contact)
    return if owner.nil?

    Whatsapp::Groups::Admission.with_owner_lock(owner, contact, &)
  end

  def find_or_create_sync_conversation(channel)
    contact_inbox = sync_contact_inbox(channel)
    return nil if contact_inbox.blank?

    contact_inbox.conversations.where(status: %i[open pending]).last ||
      contact_inbox.conversations.order(created_at: :desc).first ||
      unsaved_group_conversation(contact_inbox)
  end

  # A caller that supplied a channel means "sync this group as that inbox sees it", so
  # the thread has to come from that inbox too. Taking the contact's first contact_inbox
  # would drive the supplied channel with a conversation belonging to another one, and
  # write the result into whichever inbox happened to be first.
  #
  # Only the group's owner keeps a thread for it (Whatsapp::Groups::Admission): a sync asked
  # through any other inbox, or of a hidden group, has nowhere to file and is refused.
  def sync_contact_inbox(channel)
    owner = Whatsapp::Groups::Admission.filing_owner(contact)
    return if owner.nil?
    return owner if self.channel.blank? || owner.inbox_id == channel.inbox.id

    nil
  end

  # The sync files the roster and the group's details, not a conversation: the group's next
  # message opens that (Whatsapp::Groups::OwnerChange), and an empty thread opened by showing
  # the group would be assigned to somebody with nothing in it. The providers read only the
  # contact, the inbox and the membership off what they are handed.
  def unsaved_group_conversation(contact_inbox)
    Conversation.new(
      account_id: contact_inbox.inbox.account_id,
      inbox_id: contact_inbox.inbox_id,
      contact_id: contact.id,
      contact_inbox_id: contact_inbox.id,
      group_type: :group
    )
  end

  def validate_group_contact!
    raise ActionController::BadRequest, I18n.t('contacts.sync_group.not_a_group') if contact.group_type_individual?
    raise ActionController::BadRequest, I18n.t('contacts.sync_group.no_identifier') if contact.identifier.blank?
  end

  # The channel travels with the event because the payload it builds answers "who are we
  # in this group", and that is per inbox. Without it the listener falls back to the
  # contact's first contact inbox, which can be another number entirely.
  def dispatch_group_synced_event
    Rails.configuration.dispatcher.dispatch(
      Events::Types::CONTACT_GROUP_SYNCED,
      Time.zone.now,
      contact: contact,
      channel: channel || contact.group_channel
    )
  end
end
