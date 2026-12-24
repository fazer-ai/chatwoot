require 'rails_helper'

# An inbox set to show new groups on its own turns on a group it lists for the first time, at the
# group's first message, so the message is kept in the group's conversation in the account's system
# inbox (Whatsapp::Groups::Admission). Groups the inbox already listed when the option was turned on
# stay as they were.
describe Whatsapp::Groups::AutoShow do
  # The path of a group the system inbox still holds, which the upgrade's hourly run moves (#1138).
  include_context 'with groups filed as the system inbox release did'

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
    # A message's time is cut to the second: were the clock to turn one before the delivery, it would fall before the boundary.
    freeze_time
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

  # Turned off by hand in every inbox that kept it, the group is not brought back by an inbox that
  # shows it on its own with what it sent while it was off (#1052).
  context 'when the group was turned off by hand after the boundary' do
    before do
      first_inbox.update!(whatsapp_groups_auto_show: true)
      travel_to(4.hours.ago) do
        deliver(second_inbox, 'SEEN')
        Whatsapp::Groups::Enable.new(contact_inbox: row(second_inbox)).perform
      end
    end

    it 'keeps nothing from the time it was off when a gap shows it' do
      travel_to(90.minutes.ago) { Whatsapp::Groups::Disable.everywhere(group_contact) }

      import(first_inbox, [raw('OFF1', sent_at: 1.hour.ago)], watermark: 3.hours.ago)
      deliver(first_inbox, 'LIVE')

      expect(row(first_inbox)).to be_group_enabled
      expect(Message.where(source_id: 'LIVE')).to exist
      expect(Message.where(source_id: 'OFF1')).to be_empty
    end

    # The disable before this release stamped only the inbox's own row, and that is enough.
    it 'keeps nothing from the time it was off when it was turned off in its only inbox' do
      travel_to(90.minutes.ago) { Whatsapp::Groups::Disable.new(contact_inbox: row(second_inbox)).perform }

      import(first_inbox, [raw('OFF1', sent_at: 1.hour.ago)], watermark: 3.hours.ago)

      expect(row(first_inbox)).to be_group_enabled
      expect(Message.where(source_id: 'OFF1')).to be_empty
    end

    # A live delivery sent before the disable and replayed late keeps the group from now, not from
    # its own time, so an import after it does not file what the group sent while it was off.
    it 'keeps the group from now when a live message sent before the disable shows it' do
      sent_before = 2.hours.ago
      travel_to(90.minutes.ago) { Whatsapp::Groups::Disable.everywhere(group_contact) }

      deliver(first_inbox, 'LATE', sent_at: sent_before)
      import(first_inbox, [raw('OFF1', sent_at: 1.hour.ago)], watermark: 3.hours.ago)

      expect(row(first_inbox)).to be_group_enabled
      expect(Message.where(source_id: 'OFF1')).to be_empty
      expect(Whatsapp::Groups::SystemInbox.row_for(group_contact).group_filed_since).to be > 1.minute.ago
    end

    # Read under the group's lock: a disable that lands while the enable waits for it is counted.
    it 'reads the disable under the lock that turns the group on' do
      first_inbox.update!(whatsapp_groups_auto_show: false)
      deliver(first_inbox, 'LISTED')
      enable = Whatsapp::Groups::Enable.new(contact_inbox: row(first_inbox), filed_since: 3.hours.ago)
      disabled = false
      allow(Whatsapp::Groups::SystemInbox).to receive(:under_group_lock).and_wrap_original do |original, *args, **kwargs, &block|
        unless disabled
          disabled = true
          travel_to(90.minutes.ago) { Whatsapp::Groups::Disable.everywhere(group_contact) }
        end
        original.call(*args, **kwargs, &block)
      end

      enable.perform

      expect(row(first_inbox)).to be_group_enabled
      expect(Whatsapp::Groups::SystemInbox.row_for(group_contact).group_filed_since).to be > 1.minute.ago
    end

    it 'keeps the gap when the group was turned off before it' do
      travel_to(3.hours.ago) { Whatsapp::Groups::Disable.everywhere(group_contact) }

      import(first_inbox, [raw('GAP1', sent_at: 1.hour.ago)], watermark: 2.hours.ago)

      expect(Message.where(source_id: 'GAP1')).to exist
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
