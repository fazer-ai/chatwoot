class Contacts::SyncGroupJob < ApplicationJob
  queue_as :default

  SYNC_COOLDOWN = 15.minutes

  # The group's chat lock is held by something that takes a while (a history import, another
  # roster): the sync waits its turn instead of being lost.
  retry_on Whatsapp::Session::Inbound::Locks::Busy, wait: :polynomially_longer, attempts: 5

  # `channel` is the inbox the sync was asked for.
  #
  # A WhatsApp group is synced only while an inbox owns it, and through that inbox: a hidden
  # group gets no roster and no thread (Whatsapp::Groups::Admission). A sync that names a
  # channel runs through it or not at all: that is the inbox a person was allowed to ask
  # through, and a job queued before this rule existed carries no other flag. Automatic
  # syncs, queued by an event a member inbox saw or before the owner changed, say `reroute`
  # and run through the current owner.
  #
  # Nothing while groups are turned off, which can happen after the job was queued.
  def perform(contact, force: false, soft: false, channel: nil, reroute: false)
    return unless Whatsapp::Session::Registry.groups_enabled?
    return if !force && recently_synced?(contact)

    owner = sync_owner(contact, reroute ? nil : channel)
    return if owner.nil?

    Contacts::SyncGroupService.new(contact: contact, soft: soft, channel: owner.inbox.channel).perform
  rescue Whatsapp::Session::Errors::ProviderUnavailable => e
    Rails.logger.error "SyncGroupJob failed for contact #{contact.id}: #{e.message}"
  end

  private

  # The group's filing owner, and only when it is the inbox a request named.
  def sync_owner(contact, required_channel)
    owner = Whatsapp::Groups::Admission.filing_owner(contact)
    return owner if owner.nil? || required_channel.nil?

    owner if owner.inbox_id == required_channel.inbox.id
  end

  def recently_synced?(contact)
    last_synced = contact.additional_attributes&.dig('group_last_synced_at')
    return false if last_synced.blank?

    Time.zone.at(last_synced) > SYNC_COOLDOWN.ago
  end
end
