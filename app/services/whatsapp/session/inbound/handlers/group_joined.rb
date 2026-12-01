# The session was added to a group (or created one). The event carries the whole group,
# so the contact, its settings and its members are written without asking the provider
# anything.
class Whatsapp::Session::Inbound::Handlers::GroupJoined < Whatsapp::Session::Inbound::Handlers::Base
  def perform
    return :ignored unless capability?(:groups)
    return :ignored if payload.info.blank?

    # The long lease: this syncs the whole roster from the snapshot the event carried.
    inbound::Locks.with_chat_lock(inbox, payload.info.group.id, ttl: inbound::Locks::GROUP_SYNC_LOCK_TTL) { sync }
  end

  private

  def owned_here?(admission) = admission.filed? && !admission.relayed?

  def sync
    resolver = inbound::GroupResolver.new(inbox: inbox, group: payload.info.group, subject: payload.info.subject)
    result = resolver.perform
    # Recorded before anything is decided: being in the group is what makes an inbox
    # eligible to own it, and an owner that had left files again from here on.
    result.group_contact_inbox.mark_group_rejoined!
    conversation = resolver.event_conversation
    # The roster files every member as a contact, which a hidden group must not do: it is
    # synced once an inbox owns it (Whatsapp::Groups::OwnerChange). And only the owner
    # applies it, under its own chat lock, which hiding the group and moving its owner take:
    # a member's snapshot of the same group would be written outside it.
    return :handled unless owned_here?(resolver.admission)

    # Opened right away so the group shows up in the chat list with its history, the
    # same as a group whose first message just arrived. Reopened explicitly, because this
    # event creates no message: an inbox that locks to a single conversation hands back
    # the resolved thread of the group it was in before, and nothing else would move it
    # off resolved until somebody happens to write there.
    reopen(conversation) if conversation

    Whatsapp::Session::Groups::Syncer.new(channel: channel, group_contact: result.group_contact, info: payload.info).perform
    broadcast_roster(result.group_contact)
    :handled
  end

  # Snoozed counts as closed here: this event creates no message, so nothing triggers the
  # reopen a message would, and the restored group would stay hidden until the old snooze
  # happened to expire.
  def reopen(conversation)
    conversation.open! if conversation.resolved? || conversation.snoozed?
    conversation
  end

  # The roster changed, and an ordinary contact update does not carry `group_members`,
  # so without this an open dashboard keeps showing the members (and the admin rights)
  # the group had before, until a reload or the next participant event.
  def broadcast_roster(group_contact)
    group_contact.reload
    Rails.configuration.dispatcher.dispatch(
      Events::Types::CONTACT_GROUP_SYNCED, Time.zone.now, contact: group_contact, channel: channel
    )
  end
end
