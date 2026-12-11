# The account's own numbers in a group: which of the group's inbox rows belong to the number an
# event names.
#
# A number leaving is heard by every member inbox whose session is up, and its own session may be
# down at that moment. So whichever inbox delivers the departure, the row it marks is the one of
# the inbox that number belongs to: that row is what decides whether the inbox's replica can still
# answer the group (Whatsapp::Groups::Replicas.reply_open?). Marking is idempotent, so the same event heard by two inboxes changes
# the row once (ContactInbox#mark_group_left!). A departure only ever takes access away.
#
# A return gives access back, so only the number's own connection is taken at its word: its own add
# event. Another inbox hearing the add changes nothing.
#
# A participant an event names is not necessarily the number that heard it, so every row, the
# delivering inbox's own included, is matched only by a number that cannot be a different
# subscriber: the exact digits, or a form the country normalizer declares safe
# (`contact_candidates`), never the Argentine landline a mobile 9 strips down to. The number is the
# configured one or the one the connection confirmed it paired with. A participant the event names
# by LID alone is matched through the LID the channel paired under, or through the phone the account
# already filed for that LID (on a contact keyed by it, or on the hearing inbox's row for it, which
# is where a contact merge leaves it), without filing anything new. A phone the event names is never
# replaced by a filed one.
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

  # A departure is taken on any member's word. In a group filed in replicas
  # (Whatsapp::Groups::Replicas) each inbox tracks only its own number, from what its own connector
  # hears, so only the hearing inbox's row is marked.
  def mark_left(rows, hearing_inbox: nil)
    own_only = hearing_inbox && rows.first && Whatsapp::Groups::Replicas.group?(rows.first.contact)
    rows = rows.select { |row| row.inbox_id == hearing_inbox.id } if own_only
    rows.each(&:mark_group_left!)
  end

  # Only the delivering inbox's own row comes back, on its own word.
  def mark_returned(rows, hearing_inbox:)
    rows.select { |row| row.inbox_id == hearing_inbox.id }.each(&:mark_group_rejoined!)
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
