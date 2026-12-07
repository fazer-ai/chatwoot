# The order of a number's membership events in a WhatsApp group, kept on its row apart from whether
# it is in the group (ContactInbox#group_left?): `group_membership_at` is the time of the latest
# departure or return heard, and `group_departures` counts every departure. A return is taken only on
# evidence newer than the clock, and a return confirmed by reading the group only if no departure
# was counted while it read (Whatsapp::Groups::AccountNumbers). A departure is never discarded.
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
        Whatsapp::Groups::SystemInbox.resume_filing!(contact, since: since, after_return: true) do
          update!(group_left_at: nil, group_membership_at: [group_membership_at, read_at].compact.max)
        end
      end
    end
    Whatsapp::Groups::AudienceChange.new(group_contact: contact).perform if marked
    marked
  end

  # Evidence of a return (a join, a message) from no later than the latest membership event, or, on
  # a row marked left before the clock existed, than its departure. Compared by the second: a
  # provider can report a departure truncated to the second while a message of that same second
  # carries milliseconds, so only evidence from a later second is newer. Anything else waits for a
  # read of the group.
  def stale_group_evidence?(at)
    cutoff = group_membership_at || group_left_at
    at.present? && cutoff.present? && at.to_i <= cutoff.to_i
  end

  # Where a confirmed return counts from: the provider's time of a join ordered after the latest
  # departure. Nil otherwise (an add with no time, or one no later than the latest departure), and the
  # return then counts from the read that confirms it, which is the only evidence of when the number
  # was in.
  def group_return_since(at)
    at.floor(6) if at.present? && !stale_group_evidence?(at)
  end
end
