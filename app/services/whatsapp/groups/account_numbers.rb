# The account's own numbers in a group: which of the group's inbox rows belong to the number an
# event names.
#
# A number leaving is heard by every member inbox whose session is up, and its own session may be
# down at that moment. So whichever inbox delivers the departure, the row it marks is the one of
# the inbox that number belongs to: that row is what Whatsapp::Groups::GroupAudience reads to decide
# who still sees the group. Marking is idempotent, so the same event heard by two inboxes changes
# the row once (ContactInbox#mark_group_left!). A departure only ever takes access away.
#
# A return gives access back, so it is taken only on evidence that it is current and that it names
# this number, and the evidence comes from the number's own connection:
#
# - its own join, when the provider says when it happened (the session) and that is after the
#   latest membership event of the row (ContactInbox#group_membership_at);
# - a group message delivered through it, sent after that (`return_by_message`);
# - otherwise, a read of the group's participants through its own connection that lists it
#   (Whatsapp::Groups::ConfirmReturnJob): another inbox hearing the add, its own Baileys add, which
#   carries no time and may be a late copy, or its own timed join when the departure it would undo
#   carried no time and was heard after it, so the two cannot be ordered.
#
# A participant an event names is not necessarily the number that heard it, so every row, the
# delivering inbox's own included, is matched only by a number that cannot be a different
# subscriber: the exact digits, or a form the country normalizer declares safe
# (`contact_candidates`), never the Argentine landline a mobile 9 strips down to. The number is the
# configured one or the one the connection confirmed it paired with. A participant the event names
# by LID alone is matched through the LID the channel paired under, or through the phone the account
# already filed for that LID (on a contact keyed by it, or on the hearing inbox's row for it, which
# is where a contact merge leaves it), without filing anything new. A phone the event names is never
# replaced by a filed one. Only the departure trusts a filed phone: a return is confirmed by the
# provider's roster, read against the channel's own identity, never by contact fields an agent can
# edit.
module Whatsapp::Groups::AccountNumbers
  module_function

  # `parties` are [phone, lid] pairs, as an event names them.
  def rows_for_parties(group_contact, parties, hearing_inbox:)
    parties = Array(parties).reject { |phone, lid| phone.blank? && lid.blank? }
    return [] if group_contact.blank? || parties.empty?

    parties = with_known_phones(group_contact.account_id, parties, hearing_inbox)
    rows_owned(group_contact) { |channel| parties.any? { |phone, lid| owns?(channel, phone, lid) } }
  end

  # One lookup for every party named by LID alone.
  def with_known_phones(account_id, parties, hearing_inbox)
    lids = parties.filter_map { |phone, lid| lid_from(lid) if phone.blank? }.uniq
    known = phones_on_hearing_rows(hearing_inbox, lids).merge(known_phones(account_id, lids))
    parties.map { |phone, lid| [phone.presence || known[lid_from(lid)], lid] }
  end

  # A departure is taken on any member's word. `at` is when the provider says it happened, when it
  # says.
  def mark_left(rows, at: nil)
    rows.each { |row| row.mark_group_left!(at: at) }
  end

  # The delivering inbox's own timed join is taken at its word. Anything else (another inbox's
  # join, a join with no time, or one that cannot be ordered against an untimed departure) is
  # confirmed through the returning number's own connection.
  def mark_returned(rows, hearing_inbox:, at: nil)
    rows.each do |row|
      unordered = row.group_left? && row.unordered_group_evidence?(at)
      next row.mark_group_rejoined!(at: at) if own_timed?(row, hearing_inbox, at) && !unordered
      next unless unordered || confirmable?(row, at)

      Whatsapp::Groups::ConfirmReturnJob.request(row, since: row.group_return_since(at))
    end
  end

  def own_timed?(row, hearing_inbox, at) = at.present? && row.inbox_id == hearing_inbox.id

  # A row out of the group that the evidence is not too old to bring back.
  def confirmable?(row, at) = row.group_left? && !row.stale_group_evidence?(at)

  # A group message delivered through a number's own connection says it is in the group when the
  # message was sent. Sent after the row's latest membership event, it brings the row back, and the
  # group is kept again from that message on, so the message itself is filed.
  def return_by_message(row, sent_at:)
    return false unless returns_by_message?(row, sent_at: sent_at)

    row.mark_group_rejoined!(at: sent_at, since: sent_at)
    !row.reload.group_left?
  end

  # A message that brings its delivering inbox's number back into a group that number keeps is
  # filed, so its file is wanted even though nothing kept the group when it arrived. A blocked group
  # files nothing, so it wants no file either.
  def returning_message?(admission, message_id:, sent_at:)
    row = admission&.group_contact_inbox
    return false if row.blank? || !row.group_enabled? || row.contact&.blocked?

    returns_by_message?(row, sent_at: sent_at) && admission.stored_message(message_id).nil?
  end

  def returns_by_message?(row, sent_at:)
    row.present? && sent_at.present? && row.persisted? && row.group_left? && !row.stale_group_evidence?(sent_at)
  end

  # Whether a roster the provider returned for a group, read through `channel`, lists `channel`'s
  # own number. `parties` are [phone, lid] pairs.
  def listed?(channel, parties)
    Array(parties).any? { |phone, lid| owns?(channel, phone, lid) }
  end

  def rows_owned(group_contact)
    group_contact.contact_inboxes.includes(inbox: :channel).select do |row|
      channel = row.inbox&.channel
      channel.is_a?(Channel::Whatsapp) && yield(channel)
    end
  end

  def owns?(channel, phone, lid)
    lid = lid_from(lid)
    return true if lid.present? && Whatsapp::Session::Owner.owns_party?(channel, lid: lid)

    same_subscriber?(phone, channel.phone_number) || same_subscriber?(phone, paired_phone(channel))
  end

  # The number the connection confirmed it paired with, which can be another form of the configured
  # one (Whatsapp::Session::ConnectionStateWriter#wrong_phone?).
  def paired_phone(channel) = channel.try(:provider_connection).to_h['phone_number'].presence

  # A LID as events name it (bare digits) or as a contact identifier stores it (`<digits>@lid`).
  # Anything else, like a phone JID, is no LID.
  def lid_from(value)
    value = value.to_s
    return value.delete_suffix('@lid') if value.end_with?('@lid')

    value if value.match?(/\A\d+\z/)
  end

  def same_subscriber?(left, right)
    left = Whatsapp::Session::PhoneMatch.digits(left)
    right = Whatsapp::Session::PhoneMatch.digits(right)
    return false if left.blank? || right.blank?

    left == right || candidates(left).include?(right) || candidates(right).include?(left)
  end

  def candidates(number)
    Whatsapp::Session::PhoneMatch.normalizer_for(number)&.contact_candidates(number) || [number]
  end

  # The phones on the hearing inbox's rows keyed by these LIDs, by LID. Read only.
  def phones_on_hearing_rows(hearing_inbox, lids)
    return {} if hearing_inbox.nil? || lids.empty?

    hearing_inbox.contact_inboxes.where(source_id: lids).joins(:contact).where.not(contacts: { phone_number: [nil, ''] })
                 .pluck(:source_id, 'contacts.phone_number').to_h
  end

  # The phones the account already filed for these LIDs, by LID. Read only: a hidden group files
  # nobody.
  def known_phones(account_id, lids)
    return {} if lids.empty?

    Contact.where(account_id: account_id, identifier: lids.map { |lid| "#{lid}@lid" }).where.not(phone_number: [nil, ''])
           .pluck(:identifier, :phone_number).to_h.transform_keys { |identifier| identifier.delete_suffix('@lid') }
  end
end
