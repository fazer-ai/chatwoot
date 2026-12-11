require 'rails_helper'

# A legacy group an upgrade left turned on in a real inbox, with its old thread there and no row in
# the system inbox yet, is waiting for Whatsapp::Groups::UpgradeRestore. It must not file in a replica
# meanwhile: the restore skips groups that have one, and the old thread's history would never merge.
describe Whatsapp::Groups::Replicas do
  let(:account) { create(:account) }
  let(:token) { 'valid_token' }
  let(:channel) do
    create(:channel_whatsapp, account: account, phone_number: '+5511900000001', provider: 'baileys', validate_provider_config: false,
                              received_messages: false, provider_config: { 'webhook_verify_token' => token })
  end
  let(:inbox) { channel.inbox }
  let(:group_source_id) { '120363000000000077' }
  let(:group_jid) { "#{group_source_id}@g.us" }
  let(:group_contact) { create(:contact, account: account, identifier: group_jid, group_type: :group, name: 'Legado') }
  let!(:row) { ContactInbox.create!(inbox: inbox, contact: group_contact, source_id: group_source_id, group_enabled: true) }
  let!(:old_thread) { create(:conversation, account: account, inbox: inbox, contact: group_contact, contact_inbox: row, group_type: :group) }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    channel.update_column(:provider_config, channel.provider_config.merge('provider_url' => 'https://x.baileys.test')) # rubocop:disable Rails/SkipsModelValidations
    stub_request(:get, /group-invite-code/).to_return(status: 200, body: { code: 'ABC' }.to_json)
    stub_request(:get, /group-request-participants-list/).to_return(status: 200, body: [].to_json)
    stub_request(:get, /profile-picture-url/).to_return(status: 200, body: { data: { profilePictureUrl: nil } }.to_json)
    stub_request(:get, /group-metadata/).to_return(status: 200, body: { data: { subject: 'Legado', participants: [] } }.to_json)
    # Written by a release before replicas, which did not mark it as one.
    old_thread.update_column(:additional_attributes, {}) # rubocop:disable Rails/SkipsModelValidations
    create(:message, account: account, inbox: inbox, conversation: old_thread, message_type: :incoming, content: 'antes do upgrade',
                     source_id: 'OLD1')
    group_contact.reload
  end

  def deliver(id, text)
    message = { key: { id: id, remoteJid: group_jid, fromMe: false, participant: '98765432@lid',
                       participantAlt: '5511912345678@s.whatsapp.net' },
                pushName: 'Autora', messageTimestamp: 1.minute.from_now.to_i, message: { conversation: text } }
    Whatsapp::IncomingMessageBaileysService.new(
      inbox: inbox, params: { webhookVerifyToken: token, event: 'messages.upsert', data: { type: 'notify', messages: [message] } }
    ).perform
  end

  it 'keeps the group out of replicas, files what arrives meanwhile, and lets the restore merge both' do
    expect(described_class.group?(group_contact)).to be(false)

    deliver('PENDING1', 'durante a espera')
    expect(Conversation.group_replicas.where(contact_id: group_contact.id)).to be_empty

    Whatsapp::Groups::UpgradeRestore.new.perform

    system_inbox = Whatsapp::Groups::SystemInbox.find(account)
    thread = Conversation.find_by(contact_id: group_contact.id, inbox_id: system_inbox.id)
    expect(thread.messages.where.not(source_id: nil).pluck(:source_id)).to contain_exactly('OLD1', 'PENDING1')
    expect(Conversation.group_replicas.where(contact_id: group_contact.id)).to be_empty
  end
end
