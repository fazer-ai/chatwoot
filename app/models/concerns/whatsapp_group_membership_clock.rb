# The order of a number's membership events in a WhatsApp group, kept on its row apart from whether
# it is in the group (ContactInbox#group_left?): `group_membership_at` is the provider time of the
# latest one seen, and `group_departures` counts the departures that counted. They let a late copy
# of a join, a departure or a message change nothing, and a return confirmed by reading the group
# tell whether a departure was counted while it read (Whatsapp::Groups::AccountNumbers).
module WhatsappGroupMembershipClock
  extend ActiveSupport::Concern

  # A return the number's own connection confirmed by reading the group (Whatsapp::Groups::ConfirmReturnJob).
  # The read is no evidence once a departure was counted after it began (`departures_seen` no longer
  # matches): it may have listed the number before it left again. Otherwise the read is when the
  # number was last known in, which is what the clock then says.
  #
  # The group counts again from `since` when the join that asked for the read carried a provider
  # time ordered after the departure, so a message sent after that join and processed after the read
  # is kept. Otherwise it counts from the read: an add with no time may be a late copy, and the read
  # proves only that the number is in now.
  def confirm_group_return!(departures_seen:, read_at:, since: nil)
    marked = false
    Whatsapp::Groups::SystemInbox.under_group_lock(contact) do
      with_lock do
        next if group_left_at.nil? || group_departures != departures_seen

        marked = true
        Whatsapp::Groups::SystemInbox.resume_filing!(contact, since: since) { update!(group_left_at: nil, group_membership_at: read_at) }
      end
    end
    Whatsapp::Groups::AudienceChange.new(group_contact: contact).perform if marked
    marked
  end

  # Evidence of a return (a join, a message) from no later than the latest membership event, or, on
  # a row marked left before the clock existed, than its departure.
  def stale_group_evidence?(at)
    cutoff = group_membership_at || group_left_at
    at.present? && cutoff.present? && at.floor(6) <= cutoff
  end

  # Timed evidence of a return that cannot be ordered against the departure it would undo: the
  # departure carried no time (Baileys), so it is dated by when it was heard, and the evidence is no
  # later than that. It may predate the departure or follow it, so only a read of the group answers.
  def unordered_group_evidence?(at)
    at.present? && group_left_at.present? && group_membership_at.nil? && stale_group_evidence?(at)
  end

  # Where a confirmed return counts from: the provider's time of a join ordered after the latest
  # departure. Nil otherwise (an add with no time, or one that cannot be ordered), and the return then
  # counts from the read that confirms it, which is the only evidence of when the number was in.
  def group_return_since(at)
    at.floor(6) if at.present? && !stale_group_evidence?(at)
  end

  private

  def departure_attributes(at)
    count = { group_departures: group_departures + 1 }
    return count.merge(group_left_at: Time.current, group_membership_at: nil) if at.nil?

    count.merge(group_left_at: group_left_at || Time.current, group_membership_at: at)
  end

  # Older than the latest membership event, or the copy of a departure already counted (the same
  # provider time, heard by a second inbox). On a row out since a departure that carried no time,
  # a timed departure from no later than when that one was heard changes nothing either: the row is
  # already out, and taking its time as the clock would let a join between the two look newer than
  # the latest departure.
  def stale_departure?(at)
    return group_left_at.present? && at <= group_left_at if group_membership_at.nil?

    at < group_membership_at || (group_left_at.present? && at == group_membership_at)
  end
end
