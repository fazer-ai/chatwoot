class Contacts::SyncGroupJob < ApplicationJob
  queue_as :default

  SYNC_COOLDOWN = 15.minutes

  # `channel` is the inbox the sync was asked for. Without it the service falls back to
  # `Contact#group_channel`, which picks the group contact's first contact_inbox: an
  # arbitrary choice as soon as the same WhatsApp group is in two inboxes of one
  # account, and the sync can then run through a session that is not even connected.
  #
  # A WhatsApp group is synced only while an inbox owns it, and through that inbox, whichever
  # inbox asked: a hidden group gets no roster and no thread, and a sync asked for by a member
  # inbox, or queued before the owner changed, files into the current owner
  # (Whatsapp::Groups::Admission).
  # `channel` is still accepted from the callers that name the inbox they saw the event on.
  def perform(contact, force: false, soft: false, channel: nil) # rubocop:disable Lint/UnusedMethodArgument
    return if !force && recently_synced?(contact)

    owner = Whatsapp::Groups::Admission.filing_owner(contact)
    return if owner.nil?

    Contacts::SyncGroupService.new(contact: contact, soft: soft, channel: owner.inbox.channel).perform
  rescue Whatsapp::Session::Errors::ProviderUnavailable => e
    Rails.logger.error "SyncGroupJob failed for contact #{contact.id}: #{e.message}"
  end

  private

  def recently_synced?(contact)
    last_synced = contact.additional_attributes&.dig('group_last_synced_at')
    return false if last_synced.blank?

    Time.zone.at(last_synced) > SYNC_COOLDOWN.ago
  end
end
