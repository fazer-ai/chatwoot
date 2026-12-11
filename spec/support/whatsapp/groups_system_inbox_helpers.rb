# Two Baileys inboxes of one account in the same WhatsApp group, fed through the real inbound
# handler, for the specs of the hidden inbox WhatsApp groups are kept in (#1050). A spec that
# includes it gets `inbox_x`, `inbox_y`, the group's contact and conversation, and helpers to turn
# the group on and off in either inbox.
RSpec.shared_context 'with a WhatsApp group in two Baileys inboxes' do
  # The system inbox path, kept until the move to replicas (#1134) is rolled out everywhere: an account
  # with the internal rollout flag off still files a newly enabled group there.
  let(:account) { create(:account, settings: { 'whatsapp_group_replicas' => false }) }
  let(:token) { 'valid_token' }
  let(:channel_x) { groups_baileys_channel('+5511900000001', 'https://x.baileys.test') }
  let(:channel_y) { groups_baileys_channel('+5511900000002', 'https://y.baileys.test') }
  let(:inbox_x) { channel_x.inbox }
  let(:inbox_y) { channel_y.inbox }
  let(:group_source_id) { '120363000000000001' }
  let(:group_jid) { "#{group_source_id}@g.us" }
  let(:participant) { ['98765432@lid', '5511912345678@s.whatsapp.net'] }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    stub_request(:get, /group-invite-code/).to_return(status: 200, body: { code: 'ABC' }.to_json)
    stub_request(:get, /group-request-participants-list/).to_return(status: 200, body: [].to_json)
    stub_request(:get, /profile-picture-url/).to_return(status: 200, body: { data: { profilePictureUrl: nil } }.to_json)
    stub_request(:get, /group-metadata/).to_return(status: 200, body: { data: { subject: 'Equipe', participants: [] } }.to_json)
    stub_request(:post, /send-receipts/).to_return(status: 200, body: {}.to_json, headers: { 'Content-Type' => 'application/json' })
  end

  def groups_baileys_channel(phone, url)
    channel = create(:channel_whatsapp, account: account, phone_number: phone, provider: 'baileys', validate_provider_config: false,
                                        received_messages: false, provider_config: { 'webhook_verify_token' => token })
    channel.update_column(:provider_config, channel.provider_config.merge('provider_url' => url)) # rubocop:disable Rails/SkipsModelValidations
    channel.reload
  end

  def deliver(inbox, *messages)
    Whatsapp::IncomingMessageBaileysService.new(
      inbox: inbox, params: { webhookVerifyToken: token, event: 'messages.upsert', data: { type: 'notify', messages: messages } }
    ).perform
  end

  def deliver_update(inbox, *updates)
    Whatsapp::IncomingMessageBaileysService.new(
      inbox: inbox, params: { webhookVerifyToken: token, event: 'messages.update', data: updates }
    ).perform
  end

  def group_message(id, text: 'oi', from_me: false, author: participant, at: 1.minute.from_now)
    key = { id: id, remoteJid: group_jid, fromMe: from_me }
    unless from_me
      key[:participant] = author.first
      key[:participantAlt] = author.last
    end
    { key: key, pushName: 'Autora', messageTimestamp: at.to_i, message: { conversation: text } }
  end

  def group_contact = Contact.find_by(account: account, identifier: group_jid)
  def row_in(inbox) = inbox.contact_inboxes.find_by!(contact: group_contact)
  def system_inbox = Whatsapp::Groups::SystemInbox.find(account)
  def group_conversation = Conversation.find_by(account: account, contact: group_contact, group_type: :group)

  # The group known to both numbers and turned on in each inbox named, the way an administrator
  # does it from the inbox's Groups tab. Turning a group on opens no conversation: the first
  # message kept after it does, which the first inbox named delivers here.
  def group_on_in(*inboxes, seen_by: [inbox_x, inbox_y])
    seen_by.each_with_index { |inbox, index| deliver(inbox, group_message("SEED#{inbox.id}-#{index}", at: 1.minute.ago)) }
    inboxes.each { |inbox| Whatsapp::Groups::Enable.new(contact_inbox: row_in(inbox)).perform }
    deliver(inboxes.first, group_message("OPEN#{inboxes.first.id}", at: 30.seconds.from_now)) if inboxes.any? && group_conversation.nil?
  end

  def group_off_in(inbox)
    Whatsapp::Groups::Disable.new(contact_inbox: row_in(inbox)).perform
  end

  def agent_of(*inboxes)
    create(:user, account: account, role: :agent).tap do |user|
      inboxes.each { |inbox| create(:inbox_member, user: user, inbox: inbox) }
    end
  end
end
