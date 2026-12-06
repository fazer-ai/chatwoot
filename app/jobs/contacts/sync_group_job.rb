class Contacts::SyncGroupJob < ApplicationJob
  queue_as :default

  SYNC_COOLDOWN = 15.minutes

  # The group's chat lock is held by something that takes a while (a history import, another
  # roster): the sync waits its turn instead of being lost.
  retry_on Whatsapp::Session::Inbound::Locks::Busy, wait: :polynomially_longer, attempts: 5

  # `channel` is the inbox the sync was asked for.
  #
  # A WhatsApp group is synced only while it is kept, through a number still in it: a group that
  # is off gets no roster (Whatsapp::Groups::Admission). A sync that names a channel runs through
  # it or not at all: that is the inbox a person was allowed to ask through. Automatic syncs,
  # queued by an event a member inbox saw, say `reroute` and run through any number the group is
  # kept through (Whatsapp::Groups::Admission.sync_row).
  #
  # Nothing while groups are turned off, which can happen after the job was queued.
  def perform(contact, force: false, soft: false, channel: nil, reroute: false)
    return unless Whatsapp::Session::Registry.groups_enabled?
    return if !force && recently_synced?(contact)

    row = sync_row(contact, channel, reroute)
    return if row.nil?

    Contacts::SyncGroupService.new(contact: contact, soft: soft, channel: row.inbox.channel).perform
  rescue Whatsapp::Session::Errors::ProviderUnavailable => e
    Rails.logger.error "SyncGroupJob failed for contact #{contact.id}: #{e.message}"
  end

  private

  def sync_row(contact, channel, reroute)
    Whatsapp::Groups::Admission.sync_row(contact, reroute ? nil : channel&.inbox)
  end

  def recently_synced?(contact)
    last_synced = contact.additional_attributes&.dig('group_last_synced_at')
    return false if last_synced.blank?

    Time.zone.at(last_synced) > SYNC_COOLDOWN.ago
  end
end
