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
  def confirm_group_return!(departures_seen:, read_at:)
    marked = false
    Whatsapp::Groups::SystemInbox.under_group_lock(contact) do
      with_lock do
        next if group_left_at.nil? || group_departures != departures_seen

        marked = true
        Whatsapp::Groups::SystemInbox.resume_filing!(contact) { update!(group_left_at: nil, group_membership_at: read_at) }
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

  private

  # Older than the latest membership event, or the copy of a departure already counted (the same
  # provider time, heard by a second inbox).
  def stale_departure?(at)
    group_membership_at.present? && (at < group_membership_at || (group_left_at.present? && at == group_membership_at))
  end
end
