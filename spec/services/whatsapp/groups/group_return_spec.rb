require 'rails_helper'

# A number of the account that left a group comes back only on evidence from its own connection
# that the return is current and names it (Whatsapp::Groups::AccountNumbers): its own timed join,
# a group message delivered through it after its latest departure, or a read of the group through
# it that lists it (Whatsapp::Groups::ConfirmReturnJob). Departures and returns are ordered by the
# row's membership clock, so a late copy of either changes nothing.
RSpec.describe 'WhatsApp group returns of an account number' do # rubocop:disable RSpec/DescribeClass
  let(:account) { create(:account) }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    Redis::Alfred.with { |conn| conn.scan_each(match: 'WHATSAPP::GROUPS::CONFIRM_RETURN*').each { |key| conn.del(key) } }
  end

  describe 'through the Baileys webhook' do
    let(:token) { 'valid_token' }
    let(:channel_a) { baileys_channel('+5511900000001') }
    let(:channel_b) { baileys_channel('+5511900000002') }
    let(:inbox_a) { channel_a.inbox }
    let(:inbox_b) { channel_b.inbox }
    let(:phone_a) { channel_a.phone_number }
    let(:group_source_id) { '120363000000000088' }
    let(:group_jid) { [group_source_id, 'g.us'].join('@') }
    let(:a_listed) { [{ id: '22222222@lid', phoneNumber: '5511900000001@s.whatsapp.net' }] }
    let(:stranger) { [{ id: '77777777@lid', phoneNumber: '5511977776666@s.whatsapp.net' }] }

    before do
      stub_request(:get, /group-invite-code/).to_return(status: 200, body: { code: 'ABC' }.to_json)
      stub_request(:get, /group-request-participants-list/).to_return(status: 200, body: [].to_json)
      stub_request(:get, /profile-picture-url/).to_return(status: 200, body: { data: { profilePictureUrl: nil } }.to_json)
      stub_request(:get, /group-metadata/).to_return(status: 200, body: { subject: 'Equipe', participants: [] }.to_json)
      deliver_message(inbox_a, 'SEEN-A')
      deliver_message(inbox_b, 'SEEN-B')
      Whatsapp::Groups::Enable.new(contact_inbox: row_of(inbox_a)).perform
      deliver_participants(inbox_b, 'remove', phone_a)
      clear_enqueued_jobs
    end

    def baileys_channel(phone)
      create(:channel_whatsapp, account: account, phone_number: phone, provider: 'baileys', validate_provider_config: false,
                                received_messages: false, provider_config: { 'webhook_verify_token' => token })
    end

    def deliver_message(inbox, id, sent_at: 1.minute.from_now, message: { conversation: 'oi' })
      raw = { key: { id: id, remoteJid: group_jid, fromMe: false, participant: '98765432@lid', participantAlt: '5511912345678@s.whatsapp.net' },
              pushName: 'Autora', messageTimestamp: sent_at.to_i, message: message }
      Whatsapp::IncomingMessageBaileysService.new(
        inbox: inbox, params: { webhookVerifyToken: token, event: 'messages.upsert', data: { type: 'notify', messages: [raw] } }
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

    def metadata_of(channel) = %r{connections/(%2B|\+)#{channel.phone_number.delete('+')}/group-metadata}

    def roster(channel, participants)
      stub_request(:get, metadata_of(channel)).to_return(status: 200, body: { subject: 'Equipe', participants: participants }.to_json)
    end

    it "brings the number back when another inbox hears it added and the group, read through the number's own connection, lists it" do
      own_read = roster(channel_a, a_listed)

      perform_enqueued_jobs { deliver_participants(inbox_b, 'add', phone_a) }

      expect(row_of(inbox_a).reload).not_to be_group_left
      expect(own_read).to have_been_requested.once
      expect(a_request(:get, /group-fetch-all-participating/)).not_to have_been_made
    end

    it "keeps the number out when only the hearing inbox's roster and an edited contact say it is there" do
      roster(channel_b, a_listed)
      own_read = roster(channel_a, stranger)
      edited = Contact.find_by(account: account, phone_number: phone_a) || create(:contact, account: account, phone_number: phone_a)
      edited.update!(identifier: '77777777@lid')

      perform_enqueued_jobs { deliver_participants(inbox_b, 'add', phone_a) }

      expect(own_read).to have_been_requested.once
      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'brings back a number its own roster lists by LID alone when the add named that LID' do
      channel_a.update!(provider_connection: { 'connection' => 'open', 'lid' => '33333333' })
      roster(channel_a, [{ id: '33333333@lid' }])

      perform_enqueued_jobs { deliver_participants(inbox_b, 'add', nil, lid: '33333333') }

      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    it 'gives nothing back when a removal is processed while the read is in flight' do
      stub_request(:get, metadata_of(channel_a)).to_return(lambda do |_request|
        deliver_participants(inbox_b, 'remove', phone_a)
        { status: 200, body: { subject: 'Equipe', participants: a_listed }.to_json }
      end)

      deliver_participants(inbox_b, 'add', phone_a)
      perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob)

      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'retries a read that failed and brings the number back once one succeeds' do
      own_read = stub_request(:get, metadata_of(channel_a))
                 .to_return(status: 503, body: 'down').then
                 .to_return(status: 200, body: { subject: 'Equipe', participants: a_listed }.to_json)

      deliver_participants(inbox_b, 'add', phone_a)
      perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob)

      expect(row_of(inbox_a).reload).to be_group_left
      expect(enqueued_jobs.count { |job| job['job_class'] == 'Whatsapp::Groups::ConfirmReturnJob' }).to eq(1)

      perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob)

      expect(own_read).to have_been_requested.twice
      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    it 'stops retrying after a bounded number of failed reads and keeps the number out' do
      own_read = stub_request(:get, metadata_of(channel_a)).to_timeout

      perform_enqueued_jobs { deliver_participants(inbox_b, 'add', phone_a) }

      expect(own_read).to have_been_requested.times(Whatsapp::Groups::ConfirmReturnJob::ATTEMPTS)
      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'asks for one read when 37 other member inboxes hear the same add' do
      hearing = Array.new(37) { |index| baileys_channel(format('+55119100%05d', index)).inbox }
      hearing.each_with_index { |inbox, index| deliver_message(inbox, "SEEN-#{index}") }
      own_read = roster(channel_a, a_listed)

      hearing.each { |inbox| deliver_participants(inbox, 'add', phone_a) }

      expect(enqueued_jobs.count { |job| job['job_class'] == 'Whatsapp::Groups::ConfirmReturnJob' }).to eq(1)
      perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob)
      expect(own_read).to have_been_requested.once
      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    it 'reads nothing when the number came back by another way before the read ran' do
      own_read = roster(channel_a, a_listed)
      deliver_participants(inbox_b, 'add', phone_a)
      deliver_message(inbox_a, 'BACK-FIRST', sent_at: 2.minutes.from_now)

      perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob)

      expect(own_read).not_to have_been_requested
      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    it 'gives up without reading or touching the connection when the number is disconnected' do
      channel_a.update!(provider_connection: { 'connection' => 'close' })
      own_read = roster(channel_a, a_listed)
      deliver_participants(inbox_b, 'add', phone_a)

      perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob)

      expect(own_read).not_to have_been_requested
      expect(enqueued_jobs.count { |job| job['job_class'] == 'Whatsapp::Groups::ConfirmReturnJob' }).to eq(0)
      expect(channel_a.reload.provider_connection).to eq('connection' => 'close')
      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'retries a read whose connection was dropped without an answer' do
      own_read = stub_request(:get, metadata_of(channel_a)).to_raise(EOFError).then
                                                           .to_return(status: 200, body: { subject: 'Equipe', participants: a_listed }.to_json)
      deliver_participants(inbox_b, 'add', phone_a)

      2.times { perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob) }

      expect(own_read).to have_been_requested.twice
      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    it 'confirms its own add, which carries no time, through a read of the group' do
      own_read = roster(channel_a, a_listed)

      perform_enqueued_jobs { deliver_participants(inbox_a, 'add', phone_a) }

      expect(own_read).to have_been_requested.once
      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    it 'keeps the number out on a late copy of its own add that the current roster contradicts' do
      roster(channel_a, stranger)

      perform_enqueued_jobs { deliver_participants(inbox_a, 'add', phone_a) }

      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'brings the number back on a group message delivered through it, sent after it left, and files that message' do
      sent_at = 2.minutes.from_now

      deliver_message(inbox_a, 'BACK1', sent_at: sent_at)

      expect(row_of(inbox_a).reload).not_to be_group_left
      expect(Whatsapp::Groups::SystemInbox.row_for(row_of(inbox_a).contact).group_filed_since.to_i).to eq(sent_at.to_i)
      expect(Message.find_by(source_id: 'BACK1')).to be_present
    end

    it 'keeps the attachment of the photo that brings the number back' do
      media = stub_request(:get, channel_a.media_url('BACKPIC')).to_return(status: 200, body: 'jpeg-bytes')

      deliver_message(inbox_a, 'BACKPIC', sent_at: 2.minutes.from_now,
                                          message: { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } })

      expect(media).to have_been_requested.once
      expect(Message.find_by(source_id: 'BACKPIC').attachments.first.file.download).to eq('jpeg-bytes')
    end

    it 'compares a message with the departure of a row marked left before the clock existed' do
      row_of(inbox_a).update_columns(group_left_at: 1.minute.ago, group_membership_at: nil) # rubocop:disable Rails/SkipsModelValidations

      deliver_message(inbox_a, 'LEGACY-OLD', sent_at: 2.minutes.ago)
      expect(row_of(inbox_a).reload).to be_group_left

      deliver_message(inbox_a, 'LEGACY-NEW', sent_at: 1.minute.from_now)
      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    it 'keeps the number out on a message sent before its latest departure' do
      deliver_message(inbox_a, 'OLD1', sent_at: 1.minute.ago)

      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'reads the group its membership was created under, not the one an edited contact identifier names' do
      own_read = roster(channel_a, a_listed)
      other_read = stub_request(:get, metadata_of(channel_a)).with(query: hash_including(jid: '120363000000000099@g.us'))
                                                             .to_return(status: 200, body: { participants: a_listed }.to_json)
      row_of(inbox_a).contact.update!(identifier: '120363000000000099@g.us')

      perform_enqueued_jobs { deliver_participants(inbox_b, 'add', phone_a) }

      expect(other_read).not_to have_been_requested
      expect(own_read.with(query: hash_including(jid: group_jid))).to have_been_requested.once
      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    it 'reads again for a genuine add heard after a read that did not list the number' do
      stub_request(:get, metadata_of(channel_a)).to_return({ status: 200, body: { participants: stranger }.to_json },
                                                           { status: 200, body: { participants: a_listed }.to_json })

      perform_enqueued_jobs { deliver_participants(inbox_b, 'add', phone_a) }
      expect(row_of(inbox_a).reload).to be_group_left

      perform_enqueued_jobs { deliver_participants(inbox_b, 'add', phone_a) }
      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    it 'reads once more for an add heard while a read that did not list the number was in flight' do
      reads = 0
      stub_request(:get, metadata_of(channel_a)).to_return(lambda do |_request|
        reads += 1
        deliver_participants(inbox_b, 'add', phone_a) if reads == 1
        { status: 200, body: { participants: reads == 1 ? stranger : a_listed }.to_json }
      end)

      deliver_participants(inbox_b, 'add', phone_a)
      2.times { perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob) }

      expect(reads).to eq(2)
      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    # An add with no time may be a late copy, and the read proves only that the number is in now: the
    # group counts from the read, so nothing sent before it is filed through this return.
    it 'counts the group from the read that confirmed an add with no time' do
      roster(channel_a, a_listed)
      heard_at = Time.current
      deliver_participants(inbox_b, 'add', phone_a)

      travel_to(heard_at + 30.seconds) { perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob) }

      expect(row_of(inbox_a).reload).not_to be_group_left
      expect(Whatsapp::Groups::SystemInbox.row_for(row_of(inbox_a).contact).group_filed_since).to be >= (heard_at + 30.seconds).floor
      travel_to(heard_at + 31.seconds) { deliver_message(inbox_a, 'BEFORE-READ', sent_at: heard_at + 5.seconds) }
      expect(Message.find_by(source_id: 'BEFORE-READ')).to be_nil
    end

    it 'makes the number an active participant again once its return is confirmed, with the role the roster gives it' do
      member_contact = Contact.find_by(account: account, phone_number: phone_a) || create(:contact, account: account, phone_number: phone_a)
      member = GroupMember.find_or_create_by!(group_contact: row_of(inbox_a).contact, contact: member_contact)
      member.update!(is_active: false, role: :admin)
      own_read = roster(channel_a, a_listed)

      deliver_participants(inbox_b, 'add', phone_a)
      perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob)

      expect(member.reload).to be_is_active
      expect(member).to be_member
      expect(own_read).to have_been_requested.once
    end

    it 'downloads no file for a message that would bring the number back into a blocked group' do
      row_of(inbox_a).contact.update!(blocked: true)
      media = stub_request(:get, channel_a.media_url('BLOCKEDPIC')).to_return(status: 200, body: 'jpeg-bytes')

      deliver_message(inbox_a, 'BLOCKEDPIC', sent_at: 2.minutes.from_now,
                                             message: { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } })

      expect(media).not_to have_been_requested
    end

    it 'asks for the read again when the queue refused the first request' do
      roster(channel_a, a_listed)
      allow(Whatsapp::Groups::ConfirmReturnJob).to receive(:perform_later).and_raise(StandardError, 'queue down')

      expect { deliver_participants(inbox_b, 'add', phone_a) }.to raise_error(StandardError, 'queue down')
      allow(Whatsapp::Groups::ConfirmReturnJob).to receive(:perform_later).and_call_original
      deliver_participants(inbox_b, 'add', phone_a)

      expect(enqueued_jobs.count { |job| job['job_class'] == 'Whatsapp::Groups::ConfirmReturnJob' }).to eq(1)
    end

    it 'reads nothing through an inbox converted to a provider that reads no group' do
      own_read = roster(channel_a, a_listed)
      channel_a.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations

      deliver_participants(inbox_b, 'add', phone_a)
      perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob)

      expect(own_read).not_to have_been_requested
      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'downloads no file for a photo sent before the latest departure' do
      media = stub_request(:get, channel_a.media_url('OLDPIC')).to_return(status: 200, body: 'jpeg-bytes')

      deliver_message(inbox_a, 'OLDPIC', sent_at: 1.minute.ago,
                                         message: { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } })

      expect(media).not_to have_been_requested
      expect(row_of(inbox_a).reload).to be_group_left
    end
  end

  describe 'through the session layer' do
    let(:model) { Whatsapp::Session::Model }
    let(:channel_a) do
      create(:channel_whatsapp, account: account, phone_number: '+5541900000011', provider: 'native', validate_provider_config: false,
                                sync_templates: false)
    end
    let(:channel_b) do
      create(:channel_whatsapp, account: account, phone_number: '+5541900000012', provider: 'native', validate_provider_config: false,
                                sync_templates: false)
    end
    let(:inbox_a) { channel_a.inbox }
    let(:inbox_b) { channel_b.inbox }
    let(:group) { model::Address.group('120363041234567892') }
    let(:author) { model::Party.new(phone: '5541999990000', lid: '182736451928374', push_name: 'Ana Souza') }
    let(:number_a) { model::Party.new(phone: channel_a.phone_number.delete('+'), lid: nil, push_name: nil) }
    let(:t0) { 10.minutes.ago }

    before do
      allow(Whatsapp::Session::Registry).to receive(:capabilities_for).and_return(%w[groups])
      allow(Contacts::SyncGroupJob).to receive(:perform_later)
      allow(Whatsapp::Groups::DescribeJob).to receive(:perform_later)
      [channel_a, channel_b].each { |channel| deliver_message(channel, "3EB0SEEN#{channel.id}", sent_at: t0 - 1.minute) }
      Whatsapp::Groups::Enable.new(contact_inbox: row_of(inbox_a)).perform
    end

    def deliver(channel, payload)
      Whatsapp::Session::Inbound::Dispatcher.dispatch(channel, model::Event.build(payload, epoch: 1, seq: 1))
    end

    def millis(time) = (time.to_f * 1000).to_i

    def deliver_message(channel, id, sent_at:)
      message = model::InboundMessage.new(id: id, chat: group, sender: author, from_me: false, timestamp: millis(sent_at),
                                          content: model::Content::Text.new(body: 'oi grupo'))
      deliver(channel, model::Events::MessageReceived.new(message: message))
    end

    def deliver_change(channel, at:, **changes)
      deliver(channel, model::Events::GroupUpdated.new(group: group, actor: author, timestamp: millis(at),
                                                       changes: model::Events::GroupUpdated::Changes.new(**changes)))
    end

    def row_of(inbox) = inbox.contact_inboxes.find_by!(source_id: group.id)

    def own_roster(listed)
      participants = listed ? [model::GroupInfo::Participant.new(party: number_a, role: 'member')] : []
      info = model::GroupInfo.new(group: group, subject: 'Grupo', participants: participants)
      backend = instance_double(Whatsapp::Session::Backend, read_group: info)
      allow(Whatsapp::Session::Registry).to receive(:backend_for).and_call_original
      allow(Whatsapp::Session::Registry).to receive(:backend_for).with(having_attributes(id: channel_a.id)).and_return(backend)
      backend
    end

    # A departure is never discarded: a late one only takes access away, and the next evidence of a
    # return newer than everything heard gives it back.
    it 'takes access away on a departure delivered late, until a newer return gives it back' do
      deliver_change(channel_a, at: t0, leave: [number_a])
      deliver_change(channel_a, at: t0 + 1.minute, join: [number_a])

      deliver_change(channel_b, at: t0, leave: [number_a])
      expect(row_of(inbox_a).reload).to be_group_left

      deliver_change(channel_a, at: t0 + 2.minutes, join: [number_a])
      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    it 'marks the row on a removal in the same provider second as the read that confirmed the return' do
      own_roster(true)
      deliver_change(channel_a, at: t0, leave: [number_a])
      read_at = (t0 + 2.minutes).floor + 0.2.seconds
      travel_to(read_at, with_usec: true) { perform_enqueued_jobs { deliver_change(channel_b, at: t0 + 1.minute, join: [number_a]) } }
      expect(row_of(inbox_a).reload).not_to be_group_left

      deliver_change(channel_b, at: read_at.floor, leave: [number_a])

      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'confirms through a read its own join that carries no time' do
      backend = own_roster(true)
      deliver_change(channel_a, at: t0, leave: [number_a])

      deliver(channel_a, model::Events::GroupUpdated.new(group: group, actor: author,
                                                         changes: model::Events::GroupUpdated::Changes.new(join: [number_a])))
      expect(row_of(inbox_a).reload).to be_group_left
      perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob)

      expect(backend).to have_received(:read_group).once
      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    it 'counts the group from its own timed join, not from when the join was processed' do
      left_at = 1.minute.from_now
      travel_to(left_at) { deliver_change(channel_a, at: left_at, leave: [number_a]) }
      joined_at = left_at + 1.minute

      travel_to(left_at + 5.minutes) { deliver_change(channel_a, at: joined_at, join: [number_a]) }

      expect(Whatsapp::Groups::SystemInbox.row_for(row_of(inbox_a).contact).group_filed_since).to eq(Time.zone.at(Rational(millis(joined_at), 1000)))
    end

    it 'ignores a late copy of a join that came between two departures' do
      own_roster(false)
      deliver_change(channel_a, at: t0, leave: [number_a])
      deliver_change(channel_a, at: t0 + 1.minute, join: [number_a])
      deliver_change(channel_a, at: t0 + 2.minutes, leave: [number_a])

      perform_enqueued_jobs { deliver_change(channel_b, at: t0 + 1.minute, join: [number_a]) }
      perform_enqueued_jobs { deliver_change(channel_a, at: t0 + 1.minute, join: [number_a]) }

      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'keeps the number out on a join from the same instant as its departure' do
      deliver_change(channel_a, at: t0, leave: [number_a])

      deliver_change(channel_a, at: t0, join: [number_a])

      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'gives up without retrying when the number has no connected session' do
      backend = instance_double(Whatsapp::Session::Backend)
      allow(backend).to receive(:read_group).and_raise(Whatsapp::Session::Errors::NotConnected, 'offline')
      allow(Whatsapp::Session::Registry).to receive(:backend_for).and_call_original
      allow(Whatsapp::Session::Registry).to receive(:backend_for).with(having_attributes(id: channel_a.id)).and_return(backend)
      deliver_change(channel_b, at: t0, leave: [number_a])

      deliver_change(channel_b, at: t0 + 1.minute, join: [number_a])
      perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob)

      expect(backend).to have_received(:read_group).once
      expect(enqueued_jobs.count { |job| job['job_class'] == 'Whatsapp::Groups::ConfirmReturnJob' }).to eq(0)
      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'brings the number back on its own join, delivered late, when it is newer than every departure' do
      deliver_change(channel_a, at: t0, leave: [number_a])
      deliver_change(channel_b, at: t0 + 1.minute, leave: [number_a])

      deliver_change(channel_a, at: t0 + 2.minutes, join: [number_a])

      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    it 'keeps the number out on its own message sent between two departures' do
      deliver_change(channel_a, at: t0, leave: [number_a])
      deliver_change(channel_b, at: t0 + 2.minutes, leave: [number_a])

      deliver_message(channel_a, '3EB0BETWEEN', sent_at: t0 + 1.minute)

      expect(row_of(inbox_a).reload).to be_group_left
    end

    it "brings the number back when another inbox hears it join and the number's own session lists it" do
      backend = own_roster(true)
      deliver_change(channel_b, at: t0, leave: [number_a])

      perform_enqueued_jobs { deliver_change(channel_b, at: t0 + 1.minute, join: [number_a]) }

      expect(backend).to have_received(:read_group).once
      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    it 'confirms through a read a timed join it cannot order against a departure that carried no time' do
      backend = own_roster(true)
      deliver_change(channel_a, at: t0, leave: [number_a])
      joined_at = t0 + 1.minute
      travel_to(t0 + 2.minutes) { row_of(inbox_a).mark_group_left! }

      perform_enqueued_jobs { deliver_change(channel_a, at: joined_at, join: [number_a]) }

      expect(backend).to have_received(:read_group).once
      expect(row_of(inbox_a).reload).not_to be_group_left
    end

    it 'keeps the number out when the read for an unordered join does not list it' do
      own_roster(false)
      deliver_change(channel_a, at: t0, leave: [number_a])
      travel_to(t0 + 2.minutes) { row_of(inbox_a).mark_group_left! }

      perform_enqueued_jobs { deliver_change(channel_a, at: t0 + 1.minute, join: [number_a]) }

      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'keeps the number out on an older leave and join delivered after a departure with no time' do
      backend = own_roster(false)
      travel_to(t0 + 3.minutes) { row_of(inbox_a).mark_group_left! }

      deliver_change(channel_a, at: t0, leave: [number_a])
      perform_enqueued_jobs { deliver_change(channel_a, at: t0 + 1.minute, join: [number_a]) }

      expect(backend).to have_received(:read_group).once
      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'counts the group from the join another inbox heard, once the read confirms it' do
      own_roster(true)
      left_at = 1.minute.from_now
      travel_to(left_at) { deliver_change(channel_a, at: left_at, leave: [number_a]) }
      joined_at = left_at + 1.minute

      travel_to(joined_at + 1.second) { deliver_change(channel_b, at: joined_at, join: [number_a]) }
      travel_to(left_at + 5.minutes) { perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob) }

      expect(row_of(inbox_a).reload).not_to be_group_left
      expect(Whatsapp::Groups::SystemInbox.row_for(row_of(inbox_a).contact).group_filed_since).to eq(Time.zone.at(Rational(millis(joined_at), 1000)))
    end

    it 'keeps the number out on a message from the same second as a departure the provider truncated' do
      second = (t0 + 1.minute).floor
      deliver_change(channel_a, at: second, leave: [number_a])

      deliver_message(channel_a, '3EB0SAMESEC', sent_at: second + 0.4.seconds)

      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'keeps the departure of a row marked left before the clock existed when an older departure is replayed' do
      left_at = (t0 + 5.minutes).floor
      row_of(inbox_a).update_columns(group_left_at: left_at, group_membership_at: nil) # rubocop:disable Rails/SkipsModelValidations

      deliver_change(channel_b, at: t0, leave: [number_a])
      deliver_message(channel_a, '3EB0BETWEEN', sent_at: t0 + 2.minutes)

      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'never moves filing before the boundary an administrator set when the group was turned on' do
      boundary = Whatsapp::Groups::SystemInbox.row_for(row_of(inbox_a).contact).group_filed_since
      deliver_change(channel_a, at: t0, leave: [number_a])

      deliver_change(channel_a, at: t0 + 1.minute, join: [number_a])

      expect(row_of(inbox_a).reload).not_to be_group_left
      expect(Whatsapp::Groups::SystemInbox.row_for(row_of(inbox_a).contact).group_filed_since).to eq(boundary)
    end

    it 'retries a read the provider rate limited, within the same bounded attempts' do
      backend = instance_double(Whatsapp::Session::Backend)
      allow(backend).to receive(:read_group).and_raise(Whatsapp::Session::Errors::RateLimited, 'slow down')
      allow(Whatsapp::Session::Registry).to receive(:backend_for).and_call_original
      allow(Whatsapp::Session::Registry).to receive(:backend_for).with(having_attributes(id: channel_a.id)).and_return(backend)
      deliver_change(channel_a, at: t0, leave: [number_a])

      perform_enqueued_jobs { deliver_change(channel_b, at: t0 + 1.minute, join: [number_a]) }

      expect(backend).to have_received(:read_group).exactly(Whatsapp::Groups::ConfirmReturnJob::ATTEMPTS).times
      expect(row_of(inbox_a).reload).to be_group_left
    end

    it 'leaves the row out, with no retry, on a provider that cannot read one group by its id' do
      backend = instance_double(Whatsapp::Session::Backend)
      allow(backend).to receive(:read_group).and_raise(Whatsapp::Session::Errors::NotSupported, 'no /group/info')
      allow(Whatsapp::Session::Registry).to receive(:backend_for).and_call_original
      allow(Whatsapp::Session::Registry).to receive(:backend_for).with(having_attributes(id: channel_a.id)).and_return(backend)
      deliver_change(channel_a, at: t0, leave: [number_a])

      perform_enqueued_jobs { deliver_change(channel_b, at: t0 + 1.minute, join: [number_a]) }

      expect(backend).to have_received(:read_group).once
      expect(row_of(inbox_a).reload).to be_group_left
    end
  end

  describe 'the membership clock' do
    let(:row) { create(:contact_inbox) }
    let(:instant) { Time.zone.at(Rational(1_765_000_000_123_456, 1_000_000)) }

    it 'takes as newer only evidence from a later second than the latest membership event' do
      row.update!(group_left_at: instant, group_membership_at: instant)

      expect(row.stale_group_evidence?(instant + 0.5.seconds)).to be(true)
      expect(row.stale_group_evidence?(instant.floor + 1.second)).to be(false)
    end
  end
end
