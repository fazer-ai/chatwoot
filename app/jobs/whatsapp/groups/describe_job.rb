# Names a hidden WhatsApp group, counts its members and notes when it was created, for the inbox's
# Groups tab, which orders by that date.
#
# A group message carries no subject, and the roster sync that normally names a group files
# every member as a contact, which a hidden group must not do. This reads the group's
# metadata and keeps only its subject, size and creation.
class Whatsapp::Groups::DescribeJob < ApplicationJob
  queue_as :low

  def perform(contact_inbox)
    # Groups can be turned off after this was queued.
    return unless Whatsapp::Session::Registry.groups_enabled?
    # The number may have left the group since this was queued.
    return if contact_inbox.reload.group_left?

    group_contact = contact_inbox.contact
    subject, size, created_at = describe(contact_inbox.inbox.channel, group_contact.identifier)
    return if [subject, size, created_at].all?(&:nil?)

    attributes = {}
    attributes[:name] = subject if subject.present? && group_contact.name != subject
    group_contact.merge_json_column!(:additional_attributes, attributes: attributes,
                                                             merge: { 'group_size' => size, 'group_created_at' => created_at }.compact)
  end

  private

  # Best effort, and only this: a group gone missing or a provider hiccup leaves the name as
  # it was, and never touches the connection state the way the wrapped metadata call does
  # on an error.
  def describe(channel, jid)
    read_metadata(channel, jid)
  rescue StandardError => e
    Rails.logger.warn("[WHATSAPP GROUPS] could not describe #{jid}: #{e.message}")
    nil
  end

  def read_metadata(channel, jid)
    if channel.try(:session_provider?)
      info = channel.session_backend.group_info(
        Whatsapp::Session::Model::Commands::GroupInfo.new(group: Whatsapp::Session::Model::Address.parse(jid))
      )
      # The session contract carries every timestamp in milliseconds.
      [info&.subject, info&.size || info&.participants&.size, seconds(info&.created_at, per_second: 1000)]
    else
      metadata = channel.provider_service.group_metadata_without_error_handling(jid)
      # Baileys reports `creation` in seconds.
      [metadata[:subject], metadata[:size] || Array(metadata[:participants]).size, seconds(metadata[:creation], per_second: 1)]
    end
  end

  # A positive whole number of seconds, or nil for anything else the provider sent.
  def seconds(value, per_second:)
    return unless value.is_a?(Numeric) || value.to_s.match?(/\A\d+\z/)

    value = value.to_i / per_second
    value.positive? ? value : nil
  end
end
