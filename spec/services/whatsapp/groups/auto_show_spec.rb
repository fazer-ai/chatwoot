require 'rails_helper'

# An inbox set to show new groups on its own turns on a group it lists for the first time, at the
# group's first message, so the message is kept in the group's conversation in the account's system
# inbox (Whatsapp::Groups::Admission). Groups the inbox already listed when the option was turned on
# stay as they were.
describe Whatsapp::Groups::AutoShow do
  let(:account) { create(:account) }
  let(:token) { 'valid_token' }
  let(:first_channel) { baileys_channel('+5511900000001', 'https://first.baileys.test') }
  let(:second_channel) { baileys_channel('+5511900000002', 'https://second.baileys.test') }
  let(:first_inbox) { first_channel.inbox }
  let(:second_inbox) { second_channel.inbox }
  let(:group_jid) { ['120363000000000001', 'g.us'].join('@') }
  let(:group_source_id) { '120363000000000001' }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    stub_request(:get, /group-invite-code/).to_return(status: 200, body: { code: 'ABC' }.to_json)
    stub_request(:get, /group-request-participants-list/).to_return(status: 200, body: [].to_json)
    stub_request(:get, /profile-picture-url/).to_return(status: 200, body: { data: { profilePictureUrl: nil } }.to_json)
    stub_request(:get, /group-metadata/).to_return(status: 200, body: { data: { subject: 'Equipe', participants: [] } }.to_json)
    allow(Whatsapp::Groups::DescribeJob).to receive(:perform_later)
  end

  def baileys_channel(phone, url)
    channel = create(:channel_whatsapp, account: account, phone_number: phone, provider: 'baileys', validate_provider_config: false,
                                        received_messages: false, provider_config: { 'webhook_verify_token' => token })
    channel.update_column(:provider_config, channel.provider_config.merge('provider_url' => url)) # rubocop:disable Rails/SkipsModelValidations
    channel.reload
  end

  def raw(id, sent_at: Time.current, content: nil)
    { key: { id: id, remoteJid: group_jid, fromMe: false, participant: '98765432@lid', participantAlt: '5511912345678@s.whatsapp.net' },
      pushName: 'Autora', messageTimestamp: sent_at.to_i, message: content || { conversation: "texto #{id}" } }
  end

  def deliver(inbox, id, sent_at: Time.current, content: nil)
    Whatsapp::IncomingMessageBaileysService.new(
      inbox: inbox, params: { webhookVerifyToken: token, event: 'messages.upsert',
                              data: { type: 'notify', messages: [raw(id, sent_at: sent_at, content: content)] } }
    ).perform
  end

  def import(inbox, messages, watermark:)
    Whatsapp::Baileys::HistoryImporter.new(inbox: inbox, params: { messages: messages, watermark: watermark, requested: true }).perform
  end

  def group_contact = Contact.find_by(account: account, identifier: group_jid)
  def row(inbox) = inbox.contact_inboxes.find_by!(source_id: group_source_id)
  def system_inbox = Whatsapp::Groups::SystemInbox.find(account)

  it 'is off for a new inbox, and a new group is listed off' do
    expect(first_inbox.whatsapp_groups_auto_show).to be(false)

    deliver(first_inbox, 'NEW1')

    expect(row(first_inbox)).not_to be_group_enabled
    expect(Message.where(source_id: 'NEW1')).to be_empty
  end

  it "files a new group's first message, sent a moment before it arrived, in the group's conversation in the system inbox" do
    first_inbox.update!(whatsapp_groups_auto_show: true)

    deliver(first_inbox, 'NEW1', sent_at: 30.seconds.ago)

    expect(row(first_inbox)).to be_group_enabled
    message = Message.find_by!(source_id: 'NEW1')
    expect(message.conversation).to have_attributes(inbox_id: system_inbox.id, contact_id: group_contact.id)
    expect(first_inbox.conversations).to be_empty
  end

  it 'leaves off a group the inbox already listed when the option was turned on' do
    deliver(first_inbox, 'OLD1')
    first_inbox.update!(whatsapp_groups_auto_show: true)

    deliver(first_inbox, 'OLD2')

    expect(row(first_inbox)).not_to be_group_enabled
    expect(Message.where(source_id: %w[OLD1 OLD2])).to be_empty
  end

  # Turned off and on again: what was listed while it was off is not new.
  it 'counts from the last time the option was turned on' do
    first_inbox.update!(whatsapp_groups_auto_show: true)
    first_inbox.update!(whatsapp_groups_auto_show: false)
    deliver(first_inbox, 'OFF1')
    first_inbox.update!(whatsapp_groups_auto_show: true)

    deliver(first_inbox, 'OFF2')

    expect(row(first_inbox)).not_to be_group_enabled
  end

  it 'turns a new group on in both inboxes that show new groups, with one conversation' do
    first_inbox.update!(whatsapp_groups_auto_show: true)
    second_inbox.update!(whatsapp_groups_auto_show: true)

    deliver(first_inbox, 'BOTH1')
    deliver(second_inbox, 'BOTH2')

    expect(row(first_inbox)).to be_group_enabled
    expect(row(second_inbox)).to be_group_enabled
    expect(Conversation.where(contact_id: group_contact.id).pluck(:inbox_id)).to eq([system_inbox.id])
    expect(Message.find_by!(source_id: 'BOTH2').conversation.inbox_id).to eq(system_inbox.id)
  end

  # The file is fetched before the lock the group is shown under, so the fetch has to know the
  # message is about to show it.
  it "keeps the file of a new group's first message when it is a photo" do
    first_inbox.update!(whatsapp_groups_auto_show: true)
    media = stub_request(:get, first_channel.media_url('PIC1')).to_return(status: 200, body: 'jpeg')

    deliver(first_inbox, 'PIC1', content: { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } })

    expect(media).to have_been_requested.once
    expect(Message.find_by!(source_id: 'PIC1').attachments.count).to eq(1)
  end

  # The account knows the group through another inbox, and this one has not listed it yet.
  it 'keeps the file of the first message an inbox gets from a group off in every inbox' do
    deliver(second_inbox, 'SEEN1')
    first_inbox.update!(whatsapp_groups_auto_show: true)
    media = stub_request(:get, first_channel.media_url('PIC2')).to_return(status: 200, body: 'jpeg')

    deliver(first_inbox, 'PIC2', content: { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } })

    expect(row(first_inbox)).to be_group_enabled
    expect(media).to have_been_requested.once
    expect(Message.find_by!(source_id: 'PIC2').attachments.count).to eq(1)
  end

  # Each inbox decides for itself: turning the group off in another inbox says nothing about this one.
  it 'turns on a group it lists for the first time even when another inbox turned it off' do
    deliver(second_inbox, 'OTHER1')
    Whatsapp::Groups::Enable.new(contact_inbox: row(second_inbox)).perform
    Whatsapp::Groups::Disable.everywhere(group_contact)
    first_inbox.update!(whatsapp_groups_auto_show: true)

    deliver(first_inbox, 'JOIN1')

    expect(row(first_inbox)).to be_group_enabled
    expect(row(second_inbox)).not_to be_group_enabled
    expect(Message.find_by!(source_id: 'JOIN1').conversation.inbox_id).to eq(system_inbox.id)
  end

  it 'leaves off a group turned off by hand in this inbox' do
    first_inbox.update!(whatsapp_groups_auto_show: true)
    second_inbox.update!(whatsapp_groups_auto_show: true)
    deliver(first_inbox, 'MAN1')
    deliver(second_inbox, 'MAN1')
    Whatsapp::Groups::Disable.new(contact_inbox: row(second_inbox)).perform

    deliver(second_inbox, 'MAN2')

    expect(row(second_inbox)).not_to be_group_enabled
    expect(row(first_inbox)).to be_group_enabled
  end

  # Offline when the group was created, the inbox learns of it from the gap the import fills.
  it 'shows a new group from the messages the inbox missed while offline, and not from its archive' do
    first_inbox.update!(whatsapp_groups_auto_show: true)

    import(first_inbox, [raw('OLD1', sent_at: 5.days.ago)], watermark: 3.days.ago)
    expect(row(first_inbox)).not_to be_group_enabled

    second_inbox.update!(whatsapp_groups_auto_show: true)
    # Two frames of the same gap, the newer one imported first.
    import(second_inbox, [raw('GAP2', sent_at: 1.hour.ago)], watermark: 3.days.ago)
    import(second_inbox, [raw('GAP1', sent_at: 2.hours.ago), raw('OLD2', sent_at: 4.days.ago)], watermark: 3.days.ago)

    expect(row(second_inbox)).to be_group_enabled
    gap = Message.where(source_id: %w[GAP1 GAP2])
    expect(gap.count).to eq(2)
    expect(gap.pluck(:conversation_id).uniq.size).to eq(1)
    expect(Message.where(source_id: 'OLD2')).to be_empty
  end

  # The live message of a new group can be filed before the job importing what the inbox missed
  # while offline: the gap is kept all the same, from the boundary the history frame read.
  describe 'the gap and the live message of a new group' do
    def history_frame(inbox, messages)
      Whatsapp::IncomingMessageBaileysService.new(
        inbox: inbox, params: { webhookVerifyToken: token, event: 'messaging-history.set', data: { syncType: 3, messages: messages } }
      ).perform
    end

    def listening_until(inbox, time, source_id: 'PRE')
      conversation = create(:conversation, account: account, inbox: inbox)
      create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming, source_id: source_id,
                       created_at: time)
    end

    before do
      first_inbox.update!(whatsapp_groups_auto_show: true)
      listening_until(first_inbox, 3.hours.ago)
    end

    it 'keeps the gap when the live message shows the group before the import runs' do
      history_frame(first_inbox, [raw('ANT', sent_at: 4.hours.ago), raw('GAP1', sent_at: 2.hours.ago), raw('GAP2', sent_at: 1.hour.ago)])
      deliver(first_inbox, 'LIVE', sent_at: 1.minute.ago)
      perform_enqueued_jobs(only: Whatsapp::Baileys::HistoryImportJob)

      expect(row(first_inbox)).to be_group_enabled
      expect(Message.where(source_id: %w[GAP1 GAP2 LIVE]).count).to eq(3)
      expect(Message.where(source_id: 'ANT')).to be_empty
    end

    it 'keeps the same messages when the import runs first' do
      history_frame(first_inbox, [raw('ANT', sent_at: 4.hours.ago), raw('GAP1', sent_at: 2.hours.ago), raw('GAP2', sent_at: 1.hour.ago)])
      perform_enqueued_jobs(only: Whatsapp::Baileys::HistoryImportJob)
      deliver(first_inbox, 'LIVE', sent_at: 1.minute.ago)

      expect(row(first_inbox)).to be_group_enabled
      expect(Message.where(source_id: %w[GAP1 GAP2 LIVE]).count).to eq(3)
      expect(Message.where(source_id: 'ANT')).to be_empty
    end

    # Live traffic of another chat between two frames of the same reconnect moves the second frame's
    # own reading, and the gap the first frame queued is kept all the same.
    it 'keeps the gap of the first frame when another chat speaks before the second' do
      history_frame(first_inbox, [raw('GAP1', sent_at: 2.hours.ago)])
      listening_until(first_inbox, 30.minutes.ago, source_id: 'OTHER')
      history_frame(first_inbox, [raw('GAP2', sent_at: 20.minutes.ago)])
      deliver(first_inbox, 'LIVE', sent_at: 1.minute.ago)
      perform_enqueued_jobs(only: Whatsapp::Baileys::HistoryImportJob)

      expect(Message.where(source_id: %w[GAP1 GAP2 LIVE]).count).to eq(3)
    end

    # A second reconnect inside the first one's window keeps its own boundary once the first expires.
    it 'keeps the gap of a second reconnect after the first one is forgotten' do
      history_frame(first_inbox, [raw('GAP0', sent_at: 2.hours.ago)])
      travel_to(5.hours.from_now) do
        listening_until(first_inbox, 1.hour.ago, source_id: 'BETWEEN')
        history_frame(first_inbox, [raw('GAP1', sent_at: 30.minutes.ago)])
      end
      travel_to(7.hours.from_now) do
        deliver(first_inbox, 'LIVE', sent_at: 1.minute.ago)
        perform_enqueued_jobs(only: Whatsapp::Baileys::HistoryImportJob)
      end

      expect(Message.where(source_id: %w[GAP1 LIVE]).count).to eq(2)
    end

    # Turned off everywhere while this inbox was offline, the group is not brought back with what it
    # sent while it was off, whichever of the live message and the import comes first.
    context 'when the group was turned off everywhere during the gap' do
      before do
        travel_to(4.hours.ago) do
          deliver(second_inbox, 'SEEN')
          Whatsapp::Groups::Enable.new(contact_inbox: row(second_inbox)).perform
        end
        travel_to(90.minutes.ago) { Whatsapp::Groups::Disable.everywhere(group_contact) }
      end

      it 'keeps nothing from the time it was off when the live message comes first' do
        history_frame(first_inbox, [raw('OFF1', sent_at: 1.hour.ago)])
        deliver(first_inbox, 'LIVE', sent_at: 1.minute.ago)
        perform_enqueued_jobs(only: Whatsapp::Baileys::HistoryImportJob)

        expect(row(first_inbox)).to be_group_enabled
        expect(Message.where(source_id: 'LIVE')).to exist
        expect(Message.where(source_id: 'OFF1')).to be_empty
      end

      it 'keeps nothing from the time it was off when the import comes first' do
        history_frame(first_inbox, [raw('OFF1', sent_at: 1.hour.ago)])
        perform_enqueued_jobs(only: Whatsapp::Baileys::HistoryImportJob)
        deliver(first_inbox, 'LIVE', sent_at: Time.current)

        expect(row(first_inbox)).to be_group_enabled
        expect(Message.where(source_id: 'LIVE')).to exist
        expect(Message.where(source_id: 'OFF1')).to be_empty
      end
    end

    it 'does not reach back past a request for older messages' do
      history_frame(first_inbox, [raw('GAP1', sent_at: 2.hours.ago)])
      # Live traffic of another chat after the reconnect, which the request's own boundary counts.
      listening_until(first_inbox, 30.minutes.ago, source_id: 'OTHER')
      Whatsapp::IncomingMessageBaileysService.new(
        inbox: first_inbox,
        params: { webhookVerifyToken: token, event: 'messaging-history.set', data: { syncType: 6, messages: [raw('OLD', sent_at: 5.days.ago)] } }
      ).perform
      deliver(first_inbox, 'LIVE', sent_at: 1.minute.ago)
      perform_enqueued_jobs(only: Whatsapp::Baileys::HistoryImportJob)

      expect(Message.where(source_id: %w[GAP1 LIVE]).count).to eq(2)
    end
  end

  # A group blocked while it was on nowhere has no row in the system inbox to carry the unblock's
  # boundary, and a gap imported later must still keep nothing it sent while blocked.
  it 'keeps nothing a group sent while blocked when a gap shows it after the unblock' do
    travel_to(5.hours.ago) do
      first_inbox.update!(whatsapp_groups_auto_show: true)
      deliver(second_inbox, 'SEEN')
      group_contact.update!(blocked: true)
      deliver(first_inbox, 'BLOCKED', sent_at: Time.current)
    end
    expect(row(first_inbox)).not_to be_group_enabled
    travel_to(2.hours.ago) { group_contact.update!(blocked: false) }

    import(first_inbox, [raw('BLOCKED', sent_at: 5.hours.ago), raw('AFTER', sent_at: 1.hour.ago)], watermark: 6.hours.ago)

    expect(row(first_inbox)).to be_group_enabled
    expect(Message.where(source_id: 'AFTER')).to exist
    expect(Message.where(source_id: 'BLOCKED')).to be_empty
  end

  # The boundary only moves forward: a gap showing the group after an unblock that already moved it
  # does not bring it back to before the unblock.
  it 'keeps the unblock boundary when a gap shows a group no number kept after it' do
    first_inbox.update!(whatsapp_groups_auto_show: true)
    travel_to(5.hours.ago) do
      deliver(second_inbox, 'SEEN')
      Whatsapp::Groups::Enable.new(contact_inbox: row(second_inbox)).perform
      group_contact.update!(blocked: true)
    end
    travel_to(3.hours.ago) do
      group_contact.update!(blocked: false)
      row(second_inbox).mark_group_left!
    end

    import(first_inbox, [raw('BLOCKED', sent_at: 4.hours.ago), raw('AFTER', sent_at: 1.hour.ago)], watermark: 6.hours.ago)

    expect(row(first_inbox)).to be_group_enabled
    expect(Message.where(source_id: 'AFTER')).to exist
    expect(Message.where(source_id: 'BLOCKED')).to be_empty
  end

  it 'leaves off a new group an administrator turned off after it was shown' do
    first_inbox.update!(whatsapp_groups_auto_show: true)
    deliver(first_inbox, 'HID1')
    Whatsapp::Groups::Disable.everywhere(group_contact)

    deliver(first_inbox, 'HID2')

    expect(row(first_inbox)).not_to be_group_enabled
    expect(Message.where(source_id: 'HID2')).to be_empty
  end
end
