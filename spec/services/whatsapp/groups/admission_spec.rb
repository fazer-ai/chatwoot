require 'rails_helper'

RSpec.describe Whatsapp::Groups::Admission do
  subject(:admission) { described_class.new(inbox: second_inbox, group_contact_inbox: second_row) }

  include_context 'with a group in two inboxes'
  include_context 'with groups filed as the system inbox release did'

  let(:admin) { create(:user, account: account, role: :administrator) }

  before { Whatsapp::Groups::Enable.new(contact_inbox: first_row).perform }

  it 'files what an inbox the group is off in delivers, while another inbox keeps it' do
    expect(second_row.reload).not_to be_group_enabled
    expect(admission).to be_filed
    expect(admission.system_inbox).to eq(Whatsapp::Groups::SystemInbox.find(account))
  end

  it 'files nothing a kept group sent while it was blocked once it is unblocked' do
    system_row.update!(group_filed_since: 1.day.ago)
    group_contact.update!(blocked: true)
    sent_while_blocked = 1.hour.ago

    travel(1.minute) { group_contact.update!(blocked: false) }

    admission = described_class.new(inbox: first_inbox, group_contact_inbox: first_row.reload)
    expect(admission.admits_history_at?(sent_while_blocked)).to be(false)
    expect(admission.admits_history_at?(2.minutes.from_now)).to be(true)
  end

  it 'keeps nothing once the only inbox it is on in moved to a provider that takes no part in groups' do
    first_inbox.channel.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations

    expect(described_class.kept?(group_contact.reload)).to be(false)
    expect(described_class.new(inbox: second_inbox, group_contact_inbox: second_row.reload)).not_to be_filed
  end

  it 'files nothing for a blocked group' do
    group_contact.update!(blocked: true)

    expect(admission).not_to be_filed
  end

  it 'files nothing a provider that takes no part in groups delivers' do
    second_inbox.channel.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations

    expect(described_class.new(inbox: second_inbox.reload, group_contact_inbox: second_row)).not_to be_filed
  end

  it 'finds a message the group reserved the id for but has not confirmed' do
    # Written by the system inbox release, which named the number a reply left through.
    reserved = create(:message, conversation: system_thread, account: account, inbox: system_row.inbox, message_type: :outgoing,
                                sender: admin, sent_via_inbox_id: first_inbox.id, content_attributes: { pending_source_id: '3EB0RESERVED' },
                                provider_ingested: true)

    expect(admission.reserved_message('3EB0RESERVED')).to eq(reserved)
    expect(admission.stored_message('3EB0RESERVED')).to be_nil
  end

  it "finds a stored message only in the system inbox's conversation, not in a stray copy in a real inbox" do
    create(:message, conversation: thread_in(second_row, status: :resolved), account: account, inbox: second_inbox, source_id: '3EB0COPY')
    kept = create(:message, conversation: system_thread, account: account, inbox: system_row.inbox, source_id: '3EB0COPY')

    expect(admission.stored_message('3EB0COPY')).to eq(kept)
  end

  it 'keeps nothing once the number of the only inbox it is on in left the group' do
    first_row.mark_group_left!

    expect(admission).not_to be_filed
  end

  it 'keeps it while another inbox it is on in is still in the group' do
    Whatsapp::Groups::Enable.new(contact_inbox: second_row).perform
    first_row.mark_group_left!

    expect(admission).to be_filed
  end

  it 'admits only history sent after the group started being kept' do
    system_row.update!(group_filed_since: 1.hour.ago)

    expect(admission.admits_history_at?(2.hours.ago)).to be(false)
    expect(admission.admits_history_at?(10.minutes.ago)).to be(true)
  end

  describe '#with_lock' do
    it 'files into the same conversation after the group was turned off in one inbox and on in another meanwhile' do
      admission.system_row
      Whatsapp::Groups::Enable.new(contact_inbox: second_row).perform
      Whatsapp::Groups::Disable.new(contact_inbox: first_row).perform

      expect(admission.with_lock { admission.system_inbox }).to eq(Whatsapp::Groups::SystemInbox.find(account))
    end

    it 'files nothing sent before the group was kept again while the delivery waited' do
      admission.system_row
      Whatsapp::Groups::Disable.everywhere(group_contact)
      Whatsapp::Groups::Enable.new(contact_inbox: first_row).perform

      expect(admission.with_lock(sent_at: 1.minute.ago) { :filed }).to be_nil
      expect(admission.with_lock(sent_at: 1.minute.from_now) { :filed }).to eq(:filed)
    end

    it 'files nothing when the group was turned off everywhere while the delivery waited' do
      admission.system_row
      Whatsapp::Groups::Disable.everywhere(group_contact)

      expect(admission.with_lock { :filed }).to be_nil
    end
  end

  describe '.media_channel' do
    it 'fetches the file of a group message through the inbox that delivered it' do
      message = create(:message, conversation: system_thread, account: account, inbox: system_row.inbox,
                                 content_attributes: { described_class::DELIVERED_BY => second_inbox.id })

      expect(described_class.media_channel(message)).to eq(second_inbox.channel)
    end

    it 'falls back to the number a message was sent through, then to a number still in the group, never the system inbox' do
      Whatsapp::Groups::Enable.new(contact_inbox: second_row).perform
      # Written by the system inbox release, which named the number a reply left through.
      sent = create(:message, conversation: system_thread, account: account, inbox: system_row.inbox, message_type: :outgoing,
                              sender: admin, sent_via_inbox_id: second_inbox.id, provider_ingested: true)
      orphan = create(:message, conversation: sent.conversation, account: account, inbox: system_row.inbox,
                                content_attributes: { described_class::DELIVERED_BY => 0 })

      expect(described_class.media_channel(sent)).to eq(second_inbox.channel)
      expect(described_class.media_channel(orphan)).to eq(first_inbox.channel)
    end
  end

  it "leaves another member's media reference alone when it is not the inbox the file is fetched through" do
    message = create(:message, conversation: system_thread, account: account, inbox: system_row.inbox,
                               content_attributes: { described_class::DELIVERED_BY => second_inbox.id })
    allow(Whatsapp::Session::Inbound::MessageWriter).to receive(:media_in).and_call_original
    allow(Whatsapp::Session::HistoryMedia).to receive(:route)

    Whatsapp::Session::Inbound::MessageWriter.fetch_media_for(message, nil, inbox: first_inbox)

    expect(Whatsapp::Session::Inbound::MessageWriter).not_to have_received(:media_in)
  end

  it 'fetches a queued file through the inbox whose reference it carries' do
    message = create(:message, conversation: system_thread, account: account, inbox: system_row.inbox,
                               content_attributes: { described_class::DELIVERED_BY => second_inbox.id })
    job = Whatsapp::Session::MediaFetchJob.new

    expect(job.send(:delivering_channel, message, first_inbox.id)).to eq(first_inbox.channel)
    expect(job.send(:delivering_channel, message, nil)).to eq(second_inbox.channel)
  end

  it 'gives up a queued file whose issuing inbox is gone instead of asking another session' do
    message = create(:message, conversation: system_thread, account: account, inbox: system_row.inbox)
    job = Whatsapp::Session::MediaFetchJob.new

    expect(job.send(:delivering_channel, message, 0)).to be_nil
  end

  it 'queues a deferred file with the inbox recorded next to its reference' do
    message = create(:message, conversation: system_thread, account: account, inbox: system_row.inbox,
                               content_attributes: { 'history_media' => true, 'pending_media' => { 'kind' => 'image' },
                                                     'pending_media_inbox' => second_inbox.id })

    expect { Whatsapp::Session::HistoryMedia.enqueue(message) }
      .to have_enqueued_job(Whatsapp::Session::MediaFetchJob).with(message, { 'kind' => 'image' }, anything, second_inbox.id)
  end

  it 'does not give up a file whose reference was replaced while the refused fetch ran' do
    message = create(:message, conversation: system_thread, account: account, inbox: system_row.inbox,
                               content_attributes: { 'pending_media' => { 'kind' => 'image', 'ref' => 'new' } })
    job = Whatsapp::Session::MediaFetchJob.new
    job.instance_variable_set(:@attempted, { 'kind' => 'image', 'ref' => 'old' })

    job.send(:give_up, message, 'expired')

    expect(message.reload.is_unsupported).to be_falsey
  end

  # The tab orders by when the group was created, which only the metadata read learns: a named
  # group whose creation is unknown is read once, and never again after that.
  it 'reads a named group once when its creation is unknown' do
    allow(Whatsapp::Groups::DescribeJob).to receive(:perform_later)

    admission.record_activity!(at: Time.current)
    second_row.update_columns(group_last_activity_at: 2.minutes.ago) # rubocop:disable Rails/SkipsModelValidations
    described_class.new(inbox: second_inbox, group_contact_inbox: second_row.reload).record_activity!(at: Time.current)

    expect(Whatsapp::Groups::DescribeJob).to have_received(:perform_later).once
  end

  it 'leaves alone a named group whose creation is known' do
    allow(Whatsapp::Groups::DescribeJob).to receive(:perform_later)
    group_contact.update!(additional_attributes: { 'group_created_at' => 1_700_000_000 })

    admission.record_activity!(at: Time.current)

    expect(Whatsapp::Groups::DescribeJob).not_to have_received(:perform_later)
  end

  it 'records activity at most once a minute' do
    admission.record_activity!(at: Time.current)
    first = second_row.reload.group_last_activity_at

    admission.record_activity!(at: 30.seconds.from_now)

    expect(second_row.reload.group_last_activity_at).to eq(first)
  end
end
