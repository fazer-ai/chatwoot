# The account's own numbers in a group: which of the group's inbox rows belong to the number an
# event names.
#
# A number leaving or coming back is heard by every member inbox whose session is up, and its own
# session may be down at that moment. So whichever inbox delivers the event, the row it changes is
# the one of the inbox that number belongs to: that row is what Whatsapp::Groups::GroupAudience
# reads to decide who still sees the group. Marking is idempotent, so the same event heard by two
# inboxes changes the row once (ContactInbox#mark_group_left!, #mark_group_rejoined!).
module Whatsapp::Groups::AccountNumbers
  module_function

  # `parties` are [phone, lid] pairs, as an event names them, without filing a contact for them.
  def rows_for_parties(group_contact, parties)
    parties = Array(parties).reject { |phone, lid| phone.blank? && lid.blank? }
    return [] if parties.empty?

    rows_owned(group_contact) do |channel|
      parties.any? { |phone, lid| Whatsapp::Session::Owner.owns_party?(channel, phone: phone, lid: lid) }
    end
  end

  # The same question about participants already filed as contacts, which may carry the phone a
  # LID-only party did not.
  def rows_for_contacts(group_contact, contacts)
    contacts = Array(contacts).compact
    return [] if contacts.empty?

    rows_owned(group_contact) { |channel| contacts.any? { |contact| Whatsapp::Session::Owner.owns?(channel, contact) } }
  end

  def rows_owned(group_contact)
    return [] if group_contact.blank?

    group_contact.contact_inboxes.includes(inbox: :channel).select do |row|
      channel = row.inbox&.channel
      channel.is_a?(Channel::Whatsapp) && yield(channel)
    end
  end
end
