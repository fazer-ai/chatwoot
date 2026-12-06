require 'rails_helper'

# What a WhatsApp group sends, through the real Baileys handler, once groups are kept in the
# account's hidden system inbox (#1050): one conversation per group there, whichever number
# delivered it, which nothing that happens to a real inbox moves.
describe 'WhatsApp group inbound into the system inbox' do # rubocop:disable RSpec/DescribeClass
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:json) { { 'Content-Type' => 'application/json' } }

  it '[D1] [D2] files the first message of a group turned on in X in the system inbox' do
    group_on_in(inbox_x, seen_by: [inbox_x])
    deliver(inbox_x, group_message('M1', text: 'primeira'))

    message = Message.find_by!(source_id: 'M1')
    expect(message.inbox_id).to eq(system_inbox.id)
    expect(message.conversation.inbox_id).to eq(system_inbox.id)
    expect(message.conversation.contact_inbox.inbox_id).to eq(system_inbox.id)
    expect(system_inbox.channel).to be_a(Channel::Api)
  end

  it '[B16] [D1] files what X and Y deliver once, in the same conversation' do
    group_on_in(inbox_x)
    deliver(inbox_x, group_message('M2'))
    deliver(inbox_y, group_message('M2'))
    deliver(inbox_y, group_message('M3'))

    expect(Message.where(source_id: 'M2').count).to eq(1)
    expect(Message.where(source_id: %w[M2 M3]).pluck(:conversation_id).uniq).to eq([group_conversation.id])
    expect(Conversation.where(contact: group_contact).count).to eq(1)
  end

  it "[D3] stores what Y's own phone typed as the account's outgoing message, sent via Y" do
    group_on_in(inbox_x)
    deliver(inbox_y, group_message('M4', text: 'do celular', from_me: true))

    message = Message.find_by!(source_id: 'M4')
    expect(message).to be_outgoing
    expect(message.sent_via_inbox_id).to eq(inbox_y.id)
    expect(message.inbox_id).to eq(system_inbox.id)
  end

  it '[D3] stores what X wrote, delivered through Y, as sent via X and not as a participant' do
    group_on_in(inbox_x)
    deliver(inbox_y, group_message('M5', author: ['11111@lid', "#{channel_x.phone_number.delete('+')}@s.whatsapp.net"]))

    message = Message.find_by!(source_id: 'M5')
    expect(message).to be_outgoing
    expect(message.sent_via_inbox_id).to eq(inbox_x.id)
  end

  # Y's session has not recorded the group yet (no row of Y for it) when X delivers what Y's phone
  # wrote. It is still the account's message, sent via Y, and Y's own copy arriving later is the same.
  it '[D3] stores what Y wrote, delivered through X before Y knows the group, as sent via Y' do
    group_on_in(inbox_x, seen_by: [inbox_x])
    deliver(inbox_x, group_message('M5Y', author: ['22222@lid', "#{channel_y.phone_number.delete('+')}@s.whatsapp.net"]))
    deliver(inbox_y, group_message('M5Y', from_me: true))

    expect(Message.where(source_id: 'M5Y').count).to eq(1)
    message = Message.find_by!(source_id: 'M5Y')
    expect(message).to be_outgoing
    expect(message.sent_via_inbox_id).to eq(inbox_y.id)
  end

  it '[D3] keeps a participant from outside the account as incoming while a number of the account is not in the group' do
    group_on_in(inbox_x, seen_by: [inbox_x])
    expect(inbox_y.contact_inboxes.where(contact: group_contact)).to be_empty
    deliver(inbox_x, group_message('M5P'))

    message = Message.find_by!(source_id: 'M5P')
    expect(message).to be_incoming
    expect(message.sent_via_inbox_id).to be_nil
  end

  it '[D4] applies an edit Y receives to the message X delivered' do
    group_on_in(inbox_x)
    deliver(inbox_x, group_message('M6', text: 'antes'))
    deliver_update(inbox_y, { key: { id: 'M6', remoteJid: group_jid, fromMe: false, participant: participant.first },
                              update: { message: { editedMessage: { message: { conversation: 'depois' } } } } })

    expect(Message.find_by!(source_id: 'M6').content).to eq('depois')
  end

  it '[D7] applies a revoke Y receives to the message X delivered' do
    group_on_in(inbox_x)
    deliver(inbox_x, group_message('M7'))
    revoke = { key: { id: 'R7', remoteJid: group_jid, fromMe: false, participant: participant.first, participantAlt: participant.last },
               messageTimestamp: 2.minutes.from_now.to_i,
               message: { protocolMessage: { type: 'REVOKE', key: { id: 'M7', remoteJid: group_jid, fromMe: false } } } }
    deliver(inbox_y, revoke)

    expect(Message.find_by!(source_id: 'M7').content_attributes['deleted_by_contact']).to be(true)
  end

  it '[D8] matches the echo of a send through X, delivered by Y, with the reservation' do
    group_on_in(inbox_x, inbox_y)
    admin = create(:user, account: account, role: :administrator)
    stub_request(:post, %r{x\.baileys\.test/.*/send-message}).to_return(status: 500, body: {}.to_json, headers: json)
    Current.user = admin
    sent = create(:message, conversation: group_conversation, inbox: system_inbox, account: account, message_type: :outgoing,
                            content: 'eco', sender: admin, sent_via_inbox_id: inbox_x.id,
                            content_attributes: { pending_source_id: 'RESERVED1' })
    Current.reset

    deliver(inbox_y, group_message('RESERVED1', text: 'eco', author: ['11111@lid', "#{channel_x.phone_number.delete('+')}@s.whatsapp.net"]))

    expect(Message.where(conversation: group_conversation, content: 'eco').count).to eq(1)
    expect(sent.reload.source_id).to eq('RESERVED1')
  ensure
    Current.reset
  end

  it '[D5] keeps the reactions of X and Y to the same message apart' do
    group_on_in(inbox_x, inbox_y)
    deliver(inbox_x, group_message('M8'))
    react = lambda do |inbox, id, emoji|
      { key: { id: id, remoteJid: group_jid, fromMe: true }, messageTimestamp: 2.minutes.from_now.to_i,
        message: { reactionMessage: { text: emoji, key: { id: 'M8', remoteJid: group_jid, fromMe: false } } } }
        .then { |payload| deliver(inbox, payload) }
    end
    react.call(inbox_x, 'RX', '👍')
    react.call(inbox_y, 'RY', '🎉')

    reactions = group_conversation.messages.where("(content_attributes#>>'{}')::jsonb->>'is_reaction' = 'true'")
    expect(reactions.where.not(content: '').pluck(:sent_via_inbox_id)).to contain_exactly(inbox_x.id, inbox_y.id)
  end

  describe '[D9] nothing that happens to a real inbox moves the conversation' do
    before do
      group_on_in(inbox_x, inbox_y)
      deliver(inbox_x, group_message('BASE'))
    end

    it 'turning the group off in X: Y keeps receiving into the same conversation' do
      conversation_id = group_conversation.id
      group_off_in(inbox_x)
      deliver(inbox_y, group_message('AFTER-OFF'))

      expect(Message.find_by!(source_id: 'AFTER-OFF').conversation_id).to eq(conversation_id)
      expect(group_conversation.inbox_id).to eq(system_inbox.id)
    end

    it "[D10] deleting X: the conversation and X's messages stay, and Y keeps receiving" do
      conversation_id = group_conversation.id
      Current.user = create(:user, account: account, role: :administrator)
      sent_by_x = create(:message, conversation: group_conversation, inbox: system_inbox, account: account, message_type: :outgoing,
                                   content: 'de X', sender: Current.user, sent_via_inbox_id: inbox_x.id, source_id: 'FROM-X')
      Current.reset
      stub_request(:delete, %r{x\.baileys\.test/connections})

      perform_enqueued_jobs { inbox_x.destroy! }
      deliver(inbox_y.reload, group_message('AFTER-DELETE'))

      expect(Conversation.exists?(conversation_id)).to be(true)
      expect(Message.exists?(sent_by_x.id)).to be(true)
      expect(Message.find_by!(source_id: 'AFTER-DELETE').conversation_id).to eq(conversation_id)
    ensure
      Current.reset
    end

    # Inbox#contact_inboxes is destroyed asynchronously: until that job runs, X's row in the group
    # points to an inbox that is gone. Found in the live exercise of v3.
    it '[D10] deleting X: Y keeps receiving and replying while X\'s rows are still being removed' do
      conversation_id = group_conversation.id
      admin = create(:user, account: account, role: :administrator)
      stub_request(:delete, %r{x\.baileys\.test/connections})

      perform_enqueued_jobs(except: [ActiveRecord::DestroyAssociationAsyncJob]) { inbox_x.destroy! }
      expect(ContactInbox.where(contact: group_contact, inbox_id: inbox_x.id)).to exist

      deliver(inbox_y.reload, group_message('AFTER-DELETE-PENDING'))
      expect(Message.find_by!(source_id: 'AFTER-DELETE-PENDING').conversation_id).to eq(conversation_id)
      expect(Whatsapp::Groups::SendAs.sendable_inboxes(user: admin, conversation: group_conversation.reload)).to eq([inbox_y])
    end

    it '[D11] converting X to a provider without groups: it stops counting, Y keeps receiving' do
      conversation_id = group_conversation.id
      channel_x.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations
      deliver(inbox_y, group_message('AFTER-CONVERT'))

      expect(group_conversation.reload.audience_inbox_ids).not_to include(inbox_x.id)
      expect(Message.find_by!(source_id: 'AFTER-CONVERT').conversation_id).to eq(conversation_id)
    end

    it "X's number leaving the group: it stops counting, Y keeps receiving into the same conversation" do
      conversation_id = group_conversation.id
      row_in(inbox_x).mark_group_left!
      deliver(inbox_y, group_message('AFTER-LEFT'))

      expect(group_conversation.reload.audience_inbox_ids).not_to include(inbox_x.id)
      expect(Message.find_by!(source_id: 'AFTER-LEFT').conversation_id).to eq(conversation_id)
    end

    it 'off in every inbox: nothing is kept, and turning it on again resumes the same conversation' do
      conversation_id = group_conversation.id
      group_off_in(inbox_x)
      group_off_in(inbox_y)
      deliver(inbox_y, group_message('WHILE-OFF'))
      expect(Message.find_by(source_id: 'WHILE-OFF')).to be_nil
      expect(group_conversation.reload).to be_group_disabled

      Whatsapp::Groups::Enable.new(contact_inbox: row_in(inbox_y)).perform
      deliver(inbox_y, group_message('BACK-ON', at: 5.minutes.from_now))
      expect(Message.find_by!(source_id: 'BACK-ON').conversation_id).to eq(conversation_id)
    end
  end

  # The channels the shared context builds acknowledge nothing; a reloaded inbox's channel does.
  it '[A21] acknowledges a received group message through the inbox that delivered it' do
    group_on_in(inbox_x)

    deliver(inbox_y.reload, group_message('ACK1'))

    expect(a_request(:post, %r{y\.baileys\.test/connections/\+?5511900000002/send-receipts})
      .with { |request| request.body.include?('ACK1') }).to have_been_made.once
    expect(a_request(:post, %r{x\.baileys\.test/.*/send-receipts})).not_to have_been_made
  end
end
