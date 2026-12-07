require 'rails_helper'

# A number of the account leaves a group while its own session is down, so only another member
# inbox hears about it. Whichever inbox delivers the departure, the row of the inbox that number
# belongs to is the one marked (ContactInbox#group_left_at), since it is the row GroupAudience reads.
# A return gives access back, so only the number's own add brings its row back. Both entry paths:
# the Baileys webhook and the session layer.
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
      stub_request(:get, /group-metadata/).to_return(status: 200, body: { subject: 'Equipe', participants: [] }.to_json)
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

    def deliver_update(inbox, update)
      Whatsapp::IncomingMessageBaileysService.new(
        inbox: inbox, params: { webhookVerifyToken: token, event: 'group-participants.update', data: update }
      ).perform
    end

    def activity_lines = Message.activity.where(account: account).count

    # The group, read through `channel`'s own connection, lists `channel`'s number and nobody else's.
    def lists_own_number(channel)
      number = channel.phone_number.delete('+')
      stub_request(:get, %r{connections/(%2B|\+)#{number}/group-metadata})
        .to_return(status: 200, body: { subject: 'Equipe', participants: [{ id: '22222222@lid', phoneNumber: "#{number}@s.whatsapp.net" }] }.to_json)
    end

    context 'when the group is on in both inboxes' do
      before { turn_on(inbox_a, inbox_b) }

      it "marks the other number's row when only this inbox hears it removed, and leaves its own row alone" do
        deliver_participants(inbox_b, 'remove', channel_a.phone_number)

        expect(row_of(inbox_a).reload).to be_group_left
        expect(row_of(inbox_b).reload).not_to be_group_left
      end

      # The second copy carries no time either, so it dates the departure again (when it was heard),
      # but the row was already out: who sees the group changes once.
      it 'marks the row once whichever inbox hears the removal first' do
        allow(Whatsapp::Groups::AudienceChange).to receive(:new).and_call_original
        deliver_participants(inbox_b, 'remove', channel_a.phone_number)
        deliver_participants(inbox_a, 'remove', channel_a.phone_number)

        expect(row_of(inbox_a).reload).to be_group_left
        expect(Whatsapp::Groups::AudienceChange).to have_received(:new).with(hash_including(group_contact: row_of(inbox_a).contact)).once
        expect(row_of(inbox_b).reload).not_to be_group_left
        expect(ContactInbox.where(source_id: group_source_id, inbox: [inbox_a, inbox_b]).count).to eq(2)
      end

      it "does not bring the other number's row back when only this inbox hears it added" do
        row_of(inbox_a).mark_group_left!

        deliver_participants(inbox_b, 'add', channel_a.phone_number)

        expect(row_of(inbox_a).reload).to be_group_left
      end

      # The add carries no time, so the group is read through the number's own connection first
      # (Whatsapp::Groups::ConfirmReturnJob).
      it 'brings its own row back on its own add, once its own connection lists it' do
        row_of(inbox_b).mark_group_left!
        lists_own_number(channel_b)

        deliver_participants(inbox_b, 'add', channel_b.phone_number)
        perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob)

        expect(row_of(inbox_b).reload).not_to be_group_left
      end

      it 'changes no row of the account when the removed number is nobody in it' do
        expect { deliver_participants(inbox_b, 'remove', '+5511977776666') }
          .not_to(change { ContactInbox.where(source_id: group_source_id).order(:id).pluck(:id, :group_left_at) })
      end

      it 'writes the removal line once whichever inbox hears it first' do
        expect do
          deliver_participants(inbox_b, 'remove', channel_a.phone_number)
          deliver_participants(inbox_a, 'remove', channel_a.phone_number)
        end.to change { activity_lines }.by(1)
      end

      it 'writes the removal line once when the removed inbox hears it first' do
        expect do
          deliver_participants(inbox_a, 'remove', channel_a.phone_number)
          deliver_participants(inbox_b, 'remove', channel_a.phone_number)
        end.to change { activity_lines }.by(1)
      end

      [%w[a b], %w[b a]].each do |order|
        it "writes the removal line once when it takes out every number of the account, heard by #{order.join(' then ')}" do
          numbers = [channel_a, channel_b].map.with_index do |channel, index|
            { id: "#{55_000_000 + index}@lid", phoneNumber: "#{channel.phone_number.delete('+')}@s.whatsapp.net" }
          end
          update = { id: group_jid, action: 'remove', author: '99999999@lid', participants: numbers }

          expect { order.each { |name| deliver_update(public_send("inbox_#{name}"), update) } }.to change { activity_lines }.by(1)
        end
      end
    end

    context 'when the group is on only in the inbox whose number is removed' do
      before { turn_on(inbox_a) }

      [%w[a b], %w[b a]].each do |order|
        it "writes the removal line once, heard by #{order.join(' then ')}" do
          expect do
            order.each { |name| deliver_participants(public_send("inbox_#{name}"), 'remove', channel_a.phone_number) }
          end.to change { activity_lines }.by(1)
        end
      end
    end

    context 'when a number of the account is named by LID alone' do
      before do
        turn_on(inbox_a, inbox_b)
        create(:contact, account: account, identifier: '33333333@lid', phone_number: channel_a.phone_number)
      end

      it "marks that number's row through the phone the account filed for the LID" do
        deliver_participants(inbox_b, 'remove', nil, lid: '33333333')

        expect(row_of(inbox_a).reload).to be_group_left
      end
    end

    # A contact merge keeps the survivor's identifier, so the LID stays only as the source id of the
    # inbox's row for that person.
    context "when a LID-only number is known to the hearing inbox only through a merged contact's row" do
      before do
        turn_on(inbox_a, inbox_b)
        merged = create(:contact, account: account, identifier: 'crm-1001', phone_number: channel_a.phone_number)
        ContactInbox.create!(contact: merged, inbox: inbox_a, source_id: '44444444')
      end

      it 'marks its own row when it hears its own removal' do
        deliver_participants(inbox_a, 'remove', nil, lid: '44444444')

        expect(row_of(inbox_a).reload).to be_group_left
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

      it "does not mark the landline's row on the mobile's removal, whichever inbox hears it" do
        deliver_participants(inbox_b, 'remove', '+5491123456789')
        deliver_participants(inbox_a, 'remove', '+5491123456789')

        expect(row_of(inbox_a).reload).not_to be_group_left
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

      it 'brings its own row back from the same path, and not the other number\'s' do
        [inbox_a, inbox_b].each { |inbox| row_of(inbox).mark_group_left! }
        lists_own_number(channel_b)

        deliver_participants(inbox_b, 'add', channel_a.phone_number)
        deliver_participants(inbox_b, 'add', channel_b.phone_number)
        perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob)

        expect(row_of(inbox_a).reload).to be_group_left
        expect(row_of(inbox_b).reload).not_to be_group_left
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

    def deliver_change(channel, **changes)
      deliver(channel, model::Events::GroupUpdated.new(group: group, actor: author, timestamp: (Time.current.to_f * 1000).to_i,
                                                       changes: model::Events::GroupUpdated::Changes.new(**changes)))
    end

    def row_of(inbox) = inbox.contact_inboxes.find_by!(source_id: group.id)

    context 'when the group is on in both inboxes' do
      before { [inbox_a, inbox_b].each { |inbox| Whatsapp::Groups::Enable.new(contact_inbox: row_of(inbox)).perform } }

      it "marks the other number's row when only this inbox hears it leave, and does not bring it back on that inbox's join" do
        deliver_change(channel_b, leave: [number_a])

        expect(row_of(inbox_a).reload).to be_group_left
        expect(row_of(inbox_b).reload).not_to be_group_left

        deliver_change(channel_b, join: [number_a])

        expect(row_of(inbox_a).reload).to be_group_left
      end

      it 'brings the row back on its own join from a later second' do
        deliver_change(channel_b, leave: [number_a])

        travel(1.second) { deliver_change(channel_a, join: [number_a]) }

        expect(row_of(inbox_a).reload).not_to be_group_left
      end

      it 'marks the other number left through its LID, by the phone the account filed for it' do
        create(:contact, account: account, identifier: '445566778899@lid', phone_number: channel_a.phone_number)

        deliver_change(channel_b, leave: [model::Party.new(phone: nil, lid: '445566778899', push_name: nil)])

        expect(row_of(inbox_a).reload).to be_group_left
      end

      it 'writes the leave line once whichever inbox hears it first' do
        expect do
          deliver_change(channel_b, leave: [number_a])
          deliver_change(channel_a, leave: [number_a])
        end.to change { Message.activity.where(account: account).count }.by(1)
      end
    end

    # The hearing inbox already filed the landline, so resolving the mobile can land on that contact:
    # the phone the event names is what decides whose row it is.
    context 'when an Argentine landline is in the account and the event names the mobile with the same digits' do
      let(:channel_a) do
        create(:channel_whatsapp, account: account, phone_number: '+541123456789', provider: 'native', validate_provider_config: false,
                                  sync_templates: false)
      end

      before do
        [inbox_a, inbox_b].each { |inbox| Whatsapp::Groups::Enable.new(contact_inbox: row_of(inbox)).perform }
        landline = create(:contact, account: account, phone_number: '+541123456789')
        ContactInbox.create!(contact: landline, inbox: inbox_b, source_id: '541123456789')
      end

      it "does not mark the landline's row, whichever inbox hears it" do
        mobile = model::Party.new(phone: '5491123456789', lid: nil, push_name: nil)
        deliver_change(channel_b, leave: [mobile])
        deliver_change(channel_a, leave: [mobile])

        expect(row_of(inbox_a).reload).not_to be_group_left
      end
    end

    # An Argentine inbox set up as the landline and paired with the mobile keeps the paired number,
    # which is the one WhatsApp names it by.
    context 'when an inbox was paired with a different form of its configured number' do
      let(:channel_a) do
        create(:channel_whatsapp, account: account, phone_number: '+541123456789', provider: 'native', validate_provider_config: false,
                                  sync_templates: false, provider_connection: { 'connection' => 'open', 'phone_number' => '5491123456789' })
      end

      before { [inbox_a, inbox_b].each { |inbox| Whatsapp::Groups::Enable.new(contact_inbox: row_of(inbox)).perform } }

      it 'marks its row on a departure that names the paired number, whichever inbox hears it' do
        paired = model::Party.new(phone: '5491123456789', lid: nil, push_name: nil)

        deliver_change(channel_a, leave: [paired])
        expect(row_of(inbox_a).reload).to be_group_left

        row_of(inbox_a).mark_group_rejoined!
        deliver_change(channel_b, leave: [paired])
        expect(row_of(inbox_a).reload).to be_group_left
      end
    end

    context 'when the group is off in every inbox' do
      it "marks the other number's row from the path that files no participant" do
        deliver_change(channel_b, leave: [number_a])

        expect(row_of(inbox_a).reload).to be_group_left
        expect(row_of(inbox_b).reload).not_to be_group_left
      end
    end
  end
end
