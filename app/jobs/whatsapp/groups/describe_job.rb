# Names a hidden WhatsApp group and counts its members, for the inbox's Groups tab.
#
# A group message carries no subject, and the roster sync that normally names a group files
# every member as a contact, which a hidden group must not do. This reads the group's
# metadata and keeps only its subject and size.
class Whatsapp::Groups::DescribeJob < ApplicationJob
  queue_as :low

  def perform(contact_inbox)
    group_contact = contact_inbox.contact
    subject, size = describe(contact_inbox.inbox.channel, group_contact.identifier)
    attributes = {}
    attributes[:name] = subject if subject.present? && group_contact.name != subject
    group_contact.merge_json_column!(:additional_attributes, attributes: attributes, merge: { 'group_size' => size }.compact)
  end

  private

  def describe(channel, jid)
    if channel.try(:session_provider?)
      info = channel.session_backend.group_info(
        Whatsapp::Session::Model::Commands::GroupInfo.new(group: Whatsapp::Session::Model::Address.parse(jid))
      )
      [info&.subject, info&.size || info&.participants&.size]
    else
      metadata = channel.provider_service.group_metadata(jid)
      [metadata[:subject], metadata[:size] || Array(metadata[:participants]).size]
    end
  end
end
