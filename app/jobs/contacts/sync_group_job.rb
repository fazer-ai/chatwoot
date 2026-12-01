class Contacts::SyncGroupJob < ApplicationJob
  queue_as :default

  SYNC_COOLDOWN = 15.minutes

  # `channel` is the inbox the sync was asked for.
  #
  # A WhatsApp group is synced only while an inbox owns it, and through that inbox: a hidden
  # group gets no roster and no thread (Whatsapp::Groups::Admission). An automatic sync,
  # queued by an event a member inbox saw or before the owner changed, runs through the
  # current owner. A `strict` one, asked for by a person through the inbox they are allowed
  # to use, runs through that inbox or not at all.
  def perform(contact, force: false, soft: false, channel: nil, strict: false)
    return if !force && recently_synced?(contact)

    owner = sync_owner(contact, strict ? channel : nil)
    return if owner.nil?

    Contacts::SyncGroupService.new(contact: contact, soft: soft, channel: owner.inbox.channel).perform
  rescue Whatsapp::Session::Errors::ProviderUnavailable => e
    Rails.logger.error "SyncGroupJob failed for contact #{contact.id}: #{e.message}"
  end

  private

  # The group's filing owner, and only when it is the inbox a strict request named.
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
