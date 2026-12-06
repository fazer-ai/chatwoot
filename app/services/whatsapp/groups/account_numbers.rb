# The account's own numbers in a group: which of the group's inbox rows belong to the number an
# event names.
#
# A number leaving or coming back is heard by every member inbox whose session is up, and its own
# session may be down at that moment. So whichever inbox delivers the event, the row it changes is
# the one of the inbox that number belongs to: that row is what Whatsapp::Groups::GroupAudience
# reads to decide who still sees the group. Marking is idempotent, so the same event heard by two
# inboxes changes the row once (ContactInbox#mark_group_left!, #mark_group_rejoined!).
#
# The delivering inbox's own row is matched as it always was (Whatsapp::Session::Owner), since its
# own session is describing itself. Another inbox's row is matched only by a number that cannot be
# a different subscriber: the exact digits, or a form the country normalizer declares safe
# (`contact_candidates`), never the Argentine landline a mobile 9 strips down to. A participant
# named by LID alone is matched through the LID the channel paired under, or through the phone
# the account already filed for that LID, without filing anything new.
module Whatsapp::Groups::AccountNumbers
  module_function

  # `parties` are [phone, lid] pairs, as an event names them.
  def rows_for_parties(group_contact, parties, hearing_inbox:)
    parties = Array(parties).reject { |phone, lid| phone.blank? && lid.blank? }
    return [] if group_contact.blank? || parties.empty?

    parties = with_known_phones(group_contact.account_id, parties)
    rows_owned(group_contact) { |channel| parties.any? { |phone, lid| owns?(channel, phone, lid, hearing_inbox) } }
  end

  def with_known_phones(account_id, parties)
    parties.map { |phone, lid| [phone.presence || known_phone(account_id, lid_from(lid)), lid] }
  end

  # The same question about participants already filed as contacts, which may carry the phone a
  # LID-only party did not.
  def rows_for_contacts(group_contact, contacts, hearing_inbox:)
    contacts = Array(contacts).compact
    return [] if group_contact.blank? || contacts.empty?

    rows_owned(group_contact) do |channel|
      contacts.any? { |contact| owns?(channel, contact.phone_number, contact.identifier, hearing_inbox) }
    end
  end

  # A departure is taken on any member's word: it only ever takes access away. `at` is when it
  # happened, when the event says.
  def mark_left(rows, at: nil)
    rows.each { |row| row.mark_group_left!(at: at || Time.current) }
  end

  # A return gives access back, so a late copy of an older join must not do it. The delivering
  # inbox's own row comes back on its own word, as it always did. Another inbox's row comes back
  # only on evidence the join is current: the event's time, newer than the departure recorded
  # (ContactInbox#mark_group_rejoined!), or, for an event that carries no time, the group as the
  # provider describes it now, which the block answers with its participants as [phone, lid] pairs
  # (nil when it cannot be read, which brings nobody back).
  def mark_returned(rows, hearing_inbox:, at: nil)
    rows.each do |row|
      if row.inbox_id == hearing_inbox.id || at.present?
        row.mark_group_rejoined!(at: at)
      elsif block_given? && row.group_left_at.present? && in_group_now?(row, hearing_inbox, yield)
        row.mark_group_rejoined!
      end
    end
  end

  def in_group_now?(row, hearing_inbox, parties)
    Array(parties).any? { |phone, lid| owns?(row.inbox.channel, phone, lid, hearing_inbox) }
  end

  # A Baileys group's participants as the provider lists them now, read through `channel`, as
  # [phone, lid] pairs. Nil when the provider cannot answer, which is no reason to touch the
  # connection state the way the wrapped metadata call does on an error (Whatsapp::Groups::DescribeJob).
  def parties_in_group(channel, group_jid)
    metadata = channel.provider_service.group_metadata_without_error_handling(group_jid)
    Array(metadata&.dig(:participants)).map do |participant|
      [participant[:phoneNumber].to_s.split('@').first.presence, lid_from(participant[:id])]
    end
  rescue StandardError => e
    Rails.logger.warn "[WHATSAPP GROUPS] could not read #{group_jid} to confirm a return: #{e.message}"
    nil
  end

  def rows_owned(group_contact)
    group_contact.contact_inboxes.includes(inbox: :channel).select do |row|
      channel = row.inbox&.channel
      channel.is_a?(Channel::Whatsapp) && yield(channel)
    end
  end

  def owns?(channel, phone, lid, hearing_inbox)
    lid = lid_from(lid)
    return Whatsapp::Session::Owner.owns_party?(channel, phone: phone, lid: lid) if channel.inbox&.id == hearing_inbox&.id
    return true if lid.present? && Whatsapp::Session::Owner.owns_party?(channel, lid: lid)

    same_subscriber?(phone, channel.phone_number)
  end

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

  # The phone the account already filed for a LID, if any. Read only: a hidden group files nobody.
  def known_phone(account_id, lid)
    return if lid.blank?

    Contact.where(account_id: account_id, identifier: "#{lid}@lid").where.not(phone_number: [nil, '']).pick(:phone_number)
  end
end
