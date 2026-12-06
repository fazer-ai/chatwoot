require 'rails_helper'

# A number of the account leaves or comes back to a group while its own session is down, so only
# another member inbox hears about it. Whichever inbox delivers the event, the row of the inbox that
# number belongs to is the one marked (ContactInbox#group_left_at), since it is the row
# GroupAudience reads. Both entry paths: the Baileys webhook and the session layer.
RSpec.describe Whatsapp::Groups::AccountNumbers do
  let(:account) { create(:account) }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  describe 'through the Baileys webhook' do
    let(:token) { 'valid_token' }
    let(:channel_a) { baileys_channel('+5511900000001') }
    let(:channel_b) { baileys_channel('+5511900000002') }
    let(:inbox_a) { channel_a.inbox }
    let(:inbox_b) { channel_b.inbox }
    let(:group_source_id) { '120363000000000077' }
    let(:group_jid) { [group_source_id, 'g.us'].join('@') }

    before do
      stub_request(:get, /group-invite-code/).to_return(status: 200, body: { code: 'ABC' }.to_json)
      stub_request(:get, /group-request-participants-list/).to_return(status: 200, body: [].to_json)
      stub_request(:get, /profile-picture-url/).to_return(status: 200, body: { data: { profilePictureUrl: nil } }.to_json)
      group_has(channel_a.phone_number, channel_b.phone_number)
      deliver_message(inbox_a, 'SEEN')
      deliver_message(inbox_b, 'SEEN')
    end

    def baileys_channel(phone)
      create(:channel_whatsapp, account: account, phone_number: phone, provider: 'baileys', validate_provider_config: false,
                                received_messages: false, provider_config: { 'webhook_verify_token' => token })
    end

    def deliver_message(inbox, id)
      message = { key: { id: id, remoteJid: group_jid, fromMe: false, participant: '98765432@lid', participantAlt: '5511912345678@s.whatsapp.net' },
                  pushName: 'Autora', messageTimestamp: 1.minute.from_now.to_i, message: { conversation: 'oi' } }
      Whatsapp::IncomingMessageBaileysService.new(
        inbox: inbox, params: { webhookVerifyToken: token, event: 'messages.upsert', data: { type: 'notify', messages: [message] } }
      ).perform
    end

    # The group as the provider describes it now: who is in it.
    def group_has(*phones)
      participants = phones.map.with_index { |phone, index| { id: "#{70_000_000 + index}@lid", phoneNumber: "#{phone.delete('+')}@s.whatsapp.net" } }
      stub_request(:get, /group-metadata/).to_return(status: 200, body: { subject: 'Equipe', participants: participants }.to_json)
    end

    def deliver_participants(inbox, action, phone, lid: '22222222')
      participant = { id: "#{lid}@lid", phoneNumber: phone && "#{phone.delete('+')}@s.whatsapp.net" }.compact
      update = { id: group_jid, action: action, author: '99999999@lid', participants: [participant] }
      Whatsapp::IncomingMessageBaileysService.new(
        inbox: inbox, params: { webhookVerifyToken: token, event: 'group-participants.update', data: update }
      ).perform
    end

    def row_of(inbox) = inbox.contact_inboxes.find_by!(source_id: group_source_id)

    def turn_on(*inboxes)
      inboxes.each { |inbox| Whatsapp::Groups::Enable.new(contact_inbox: row_of(inbox)).perform }
    end

    context 'when the group is on in both inboxes' do
      before { turn_on(inbox_a, inbox_b) }

      it "marks the other number's row when only this inbox hears it removed, and leaves its own row alone" do
        deliver_participants(inbox_b, 'remove', channel_a.phone_number)

        expect(row_of(inbox_a).reload).to be_group_left
        expect(row_of(inbox_b).reload).not_to be_group_left
      end

      it 'marks the row once whichever inbox hears the removal first' do
        deliver_participants(inbox_b, 'remove', channel_a.phone_number)
        left_at = row_of(inbox_a).reload.group_left_at
        deliver_participants(inbox_a, 'remove', channel_a.phone_number)

        expect(row_of(inbox_a).reload.group_left_at).to eq(left_at)
        expect(row_of(inbox_b).reload).not_to be_group_left
        expect(ContactInbox.where(source_id: group_source_id, inbox: [inbox_a, inbox_b]).count).to eq(2)
      end

      it "brings the other number's row back when only this inbox hears it added" do
        row_of(inbox_a).mark_group_left!

        deliver_participants(inbox_b, 'add', channel_a.phone_number)

        expect(row_of(inbox_a).reload).not_to be_group_left
        expect(row_of(inbox_b).reload).not_to be_group_left
      end

      it 'changes no row of the account when the removed number is nobody in it' do
        expect { deliver_participants(inbox_b, 'remove', '+5511977776666') }
          .not_to(change { ContactInbox.where(source_id: group_source_id).order(:id).pluck(:id, :group_left_at) })
      end

      it 'keeps the other number out when a late copy of an older add arrives after it was removed' do
        deliver_participants(inbox_b, 'remove', channel_a.phone_number)
        group_has(channel_b.phone_number)

        deliver_participants(inbox_b, 'add', channel_a.phone_number)

        expect(row_of(inbox_a).reload).to be_group_left
      end

      it 'keeps the other number out when the group cannot be read to confirm the add' do
        deliver_participants(inbox_b, 'remove', channel_a.phone_number)
        stub_request(:get, /group-metadata/).to_return(status: 500)

        deliver_participants(inbox_b, 'add', channel_a.phone_number)

        expect(row_of(inbox_a).reload).to be_group_left
      end

      it 'brings its own row back on its own add without asking the group' do
        row_of(inbox_b).mark_group_left!
        stub_request(:get, /group-metadata/).to_return(status: 500)

        deliver_participants(inbox_b, 'add', channel_b.phone_number)

        expect(row_of(inbox_b).reload).not_to be_group_left
      end

      it 'writes the removal line once whichever inbox hears it first' do
        expect do
          deliver_participants(inbox_b, 'remove', channel_a.phone_number)
          deliver_participants(inbox_a, 'remove', channel_a.phone_number)
        end.to change { Message.activity.where(account: account).count }.by(1)
      end

      [%w[a b], %w[b a]].each do |order|
        it "writes the removal line once when it takes out every number of the account, heard by #{order.join(' then ')}" do
          numbers = [channel_a, channel_b].map.with_index do |channel, index|
            { id: "#{55_000_000 + index}@lid", phoneNumber: "#{channel.phone_number.delete('+')}@s.whatsapp.net" }
          end
          update = { id: group_jid, action: 'remove', author: '99999999@lid', participants: numbers }

          expect do
            order.each do |name|
              Whatsapp::IncomingMessageBaileysService.new(
                inbox: public_send("inbox_#{name}"), params: { webhookVerifyToken: token, event: 'group-participants.update', data: update }
              ).perform
            end
          end.to change { Message.activity.where(account: account).count }.by(1)
        end
      end

      it 'writes the removal line once when the removed inbox hears it first' do
        expect do
          deliver_participants(inbox_a, 'remove', channel_a.phone_number)
          deliver_participants(inbox_b, 'remove', channel_a.phone_number)
        end.to change { Message.activity.where(account: account).count }.by(1)
      end
    end

    context 'when a number of the account is named by LID alone' do
      before do
        turn_on(inbox_a, inbox_b)
        create(:contact, account: account, identifier: '33333333@lid', phone_number: channel_a.phone_number)
      end

      it "marks and brings back that number's row through the phone the account filed for the LID" do
        deliver_participants(inbox_b, 'remove', nil, lid: '33333333')
        expect(row_of(inbox_a).reload).to be_group_left

        deliver_participants(inbox_b, 'add', nil, lid: '33333333')
        expect(row_of(inbox_a).reload).not_to be_group_left
      end
    end

    context 'when the LID-only number leaves a group that is off everywhere' do
      before { create(:contact, account: account, identifier: '33333333@lid', phone_number: channel_a.phone_number) }

      it "marks that number's row without filing anyone" do
        expect { deliver_participants(inbox_b, 'remove', nil, lid: '33333333') }.not_to change(Contact, :count)

        expect(row_of(inbox_a).reload).to be_group_left
      end
    end

    context 'when an Argentine landline is in the account and the mobile with the same digits is not' do
      let(:channel_a) { baileys_channel('+541123456789') }

      before { turn_on(inbox_a, inbox_b) }

      it "neither marks the landline's row on the mobile's removal nor brings it back on the mobile's add" do
        deliver_participants(inbox_b, 'remove', '+5491123456789')
        expect(row_of(inbox_a).reload).not_to be_group_left

        row_of(inbox_a).mark_group_left!
        group_has('+5491123456789', channel_b.phone_number)
        deliver_participants(inbox_b, 'add', '+5491123456789')
        expect(row_of(inbox_a).reload).to be_group_left
      end
    end

    context 'when the group is on in the hearing inbox only' do
      before { turn_on(inbox_b) }

      it "marks the other number's row, which lists the group off" do
        deliver_participants(inbox_b, 'remove', channel_a.phone_number)

        expect(row_of(inbox_a).reload).to be_group_left
      end
    end

    context 'when the group is off in every inbox' do
      it "marks the other number's row from the path that files no participant" do
        deliver_participants(inbox_b, 'remove', channel_a.phone_number)

        expect(row_of(inbox_a).reload).to be_group_left
        expect(row_of(inbox_b).reload).not_to be_group_left
      end

      it "brings the other number's row back from the same path" do
        row_of(inbox_a).mark_group_left!

        deliver_participants(inbox_b, 'add', channel_a.phone_number)

        expect(row_of(inbox_a).reload).not_to be_group_left
      end
    end

    it "does not touch a number's row in another account" do
      other_account = create(:account)
      other = create(:channel_whatsapp, account: other_account, phone_number: '+5511900000009', provider: 'baileys',
                                        validate_provider_config: false, received_messages: false,
                                        provider_config: { 'webhook_verify_token' => token })
      other_row = ContactInbox.create!(inbox: other.inbox, source_id: group_source_id,
                                       contact: create(:contact, account: other_account, identifier: group_jid, group_type: :group))
      turn_on(inbox_b)

      deliver_participants(inbox_b, 'remove', other.phone_number)

      expect(other_row.reload).not_to be_group_left
    end
  end

  describe 'through the session layer' do
    let(:model) { Whatsapp::Session::Model }
    let(:channel_a) do
      create(:channel_whatsapp, account: account, phone_number: '+5541900000001', provider: 'native', validate_provider_config: false,
                                sync_templates: false)
    end
    let(:channel_b) do
      create(:channel_whatsapp, account: account, phone_number: '+5541900000002', provider: 'native', validate_provider_config: false,
                                sync_templates: false)
    end
    let(:inbox_a) { channel_a.inbox }
    let(:inbox_b) { channel_b.inbox }
    let(:group) { model::Address.group('120363041234567891') }
    let(:author) { model::Party.new(phone: '5541999990000', lid: '182736451928374', push_name: 'Ana Souza') }
    let(:number_a) { model::Party.new(phone: channel_a.phone_number.delete('+'), lid: nil, push_name: nil) }

    before do
      allow(Whatsapp::Session::Registry).to receive(:capabilities_for).and_return(%w[groups])
      allow(Contacts::SyncGroupJob).to receive(:perform_later)
      allow(Whatsapp::Groups::DescribeJob).to receive(:perform_later)
      [channel_a, channel_b].each { |channel| deliver_message(channel, "3EB0SEEN#{channel.id}") }
    end

    def deliver(channel, payload)
      Whatsapp::Session::Inbound::Dispatcher.dispatch(channel, model::Event.build(payload, epoch: 1, seq: 1))
    end

    def deliver_message(channel, id)
      message = model::InboundMessage.new(id: id, chat: group, sender: author, from_me: false, timestamp: (1.minute.from_now.to_f * 1000).to_i,
                                          content: model::Content::Text.new(body: 'oi grupo'))
      deliver(channel, model::Events::MessageReceived.new(message: message))
    end

    def deliver_change(channel, at: Time.current, **changes)
      deliver(channel, model::Events::GroupUpdated.new(group: group, actor: author, timestamp: (at.to_f * 1000).to_i,
                                                       changes: model::Events::GroupUpdated::Changes.new(**changes)))
    end

    def row_of(inbox) = inbox.contact_inboxes.find_by!(source_id: group.id)

    context 'when the group is on in both inboxes' do
      before { [inbox_a, inbox_b].each { |inbox| Whatsapp::Groups::Enable.new(contact_inbox: row_of(inbox)).perform } }

      it "marks the other number's row when only this inbox hears it leave, and brings it back on its join" do
        deliver_change(channel_b, leave: [number_a])

        expect(row_of(inbox_a).reload).to be_group_left
        expect(row_of(inbox_b).reload).not_to be_group_left

        deliver_change(channel_b, join: [number_a])

        expect(row_of(inbox_a).reload).not_to be_group_left
      end

      it 'keeps the other number out when a late copy of an older join arrives after its leave' do
        deliver_change(channel_b, at: 1.minute.ago, leave: [number_a])

        deliver_change(channel_b, at: 2.minutes.ago, join: [number_a])

        expect(row_of(inbox_a).reload).to be_group_left
      end

      it 'keeps the other number out on a join that says nothing of when it happened' do
        deliver_change(channel_b, leave: [number_a])

        deliver(channel_b, model::Events::GroupUpdated.new(group: group, actor: author, timestamp: nil,
                                                           changes: model::Events::GroupUpdated::Changes.new(join: [number_a])))

        expect(row_of(inbox_a).reload).to be_group_left
      end

      it 'brings the other number back on a join through its LID, by the phone the account filed for it' do
        create(:contact, account: account, identifier: '445566778899@lid', phone_number: channel_a.phone_number)
        by_lid = model::Party.new(phone: nil, lid: '445566778899', push_name: nil)
        deliver_change(channel_b, at: 1.minute.ago, leave: [by_lid])
        expect(row_of(inbox_a).reload).to be_group_left

        deliver_change(channel_b, join: [by_lid])

        expect(row_of(inbox_a).reload).not_to be_group_left
      end

      it 'writes the leave line once whichever inbox hears it first' do
        expect do
          deliver_change(channel_b, leave: [number_a])
          deliver_change(channel_a, leave: [number_a])
        end.to change { Message.activity.where(account: account).count }.by(1)
      end
    end

    context 'when the group is off in every inbox' do
      it "marks the other number's row from the path that files no participant, and brings it back" do
        deliver_change(channel_b, leave: [number_a])

        expect(row_of(inbox_a).reload).to be_group_left
        expect(row_of(inbox_b).reload).not_to be_group_left

        deliver_change(channel_b, join: [number_a])

        expect(row_of(inbox_a).reload).not_to be_group_left
      end
    end
  end
end
