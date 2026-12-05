require 'rails_helper'

RSpec.describe Whatsapp::Groups::Admission do
  subject(:admission) { described_class.new(inbox: second_inbox, group_contact_inbox: second_row) }

  include_context 'with a group in two inboxes'

  before { first_row.update!(group_role: :owner) }

  it 'files a group another inbox owns in that inbox' do
    expect(admission).to be_filed
    expect(admission).to be_relayed
    expect(admission.owner_inbox).to eq(first_inbox)
  end

  it 'files nothing an owned group sent while it was blocked once it is unblocked' do
    first_row.update!(group_role: :owner, group_filed_since: 1.day.ago)
    group_contact.update!(blocked: true)
    sent_while_blocked = 1.hour.ago

    travel(1.minute) { group_contact.update!(blocked: false) }

    admission = described_class.new(inbox: first_inbox, group_contact_inbox: first_row.reload)
    expect(admission.admits_history_at?(sent_while_blocked)).to be(false)
    expect(admission.admits_history_at?(2.minutes.from_now)).to be(true)
  end

  it 'files nothing through an owner whose provider no longer handles groups' do
    first_row.update!(group_role: :owner)
    first_inbox.channel.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations

    expect(described_class.filing_owner(group_contact.reload)).to be_nil
    expect(described_class.new(inbox: second_inbox, group_contact_inbox: second_row.reload)).not_to be_filed
  end

  it 'files nothing for a blocked group' do
    group_contact.update!(blocked: true)

    expect(admission).not_to be_filed
  end

  it 'finds a message the owner reserved the id for but has not confirmed' do
    reserved = create(:message, conversation: thread_in(first_row), account: account, inbox: first_inbox, message_type: :outgoing,
                                content_attributes: { pending_source_id: '3EB0RESERVED' })

    expect(admission.reserved_message('3EB0RESERVED')).to eq(reserved)
    expect(admission.stored_message('3EB0RESERVED')).to be_nil
  end

  it "finds a relayed target only in the owner's threads, not in a retired copy elsewhere" do
    create(:message, conversation: thread_in(second_row, status: :resolved), account: account, inbox: second_inbox, source_id: '3EB0COPY')
    kept = create(:message, conversation: thread_in(first_row), account: account, inbox: first_inbox, source_id: '3EB0COPY')

    expect(admission.stored_message('3EB0COPY')).to eq(kept)
  end

  it 'files nothing while the owner has left the group' do
    first_row.mark_group_left!

    expect(admission).not_to be_filed
  end

  it 'admits only history sent after the group stopped being hidden' do
    first_row.update!(group_filed_since: 1.hour.ago)

    expect(admission.admits_history_at?(2.hours.ago)).to be(false)
    expect(admission.admits_history_at?(10.minutes.ago)).to be(true)
  end

  describe '#with_lock' do
    it 'files into the inbox the conversation moved to while the delivery waited' do
      admission.owner
      Whatsapp::Groups::Enable.new(contact_inbox: second_row).perform
      Whatsapp::Groups::Disable.new(contact_inbox: first_row).perform

      yielded_owner = admission.with_lock { admission.owner_inbox }

      expect(yielded_owner).to eq(second_inbox)
    end

    it 'files nothing sent before the group was shown again while the delivery waited' do
      admission.owner
      Whatsapp::Groups::Disable.everywhere(group_contact)
      Whatsapp::Groups::Enable.new(contact_inbox: first_row).perform

      expect(admission.with_lock(sent_at: 1.minute.ago) { :filed }).to be_nil
      expect(admission.with_lock(sent_at: 1.minute.from_now) { :filed }).to eq(:filed)
    end

    it 'files nothing when the group was turned off everywhere while the delivery waited' do
      admission.owner
      Whatsapp::Groups::Disable.everywhere(group_contact)

      expect(admission.with_lock { :filed }).to be_nil
    end
  end

  it 'fetches the file of a relayed message through the inbox that delivered it' do
    message = create(:message, conversation: thread_in(first_row), account: account, inbox: first_inbox,
                               content_attributes: { described_class::DELIVERED_BY => second_inbox.id })

    expect(described_class.media_channel(message)).to eq(second_inbox.channel)
  end

  it "leaves another member's media reference alone when it is not the inbox the file is fetched through" do
    message = create(:message, conversation: thread_in(first_row), account: account, inbox: first_inbox,
                               content_attributes: { described_class::DELIVERED_BY => second_inbox.id })
    allow(Whatsapp::Session::Inbound::MessageWriter).to receive(:media_in).and_call_original
    allow(Whatsapp::Session::HistoryMedia).to receive(:route)

    Whatsapp::Session::Inbound::MessageWriter.fetch_media_for(message, nil, inbox: first_inbox)

    expect(Whatsapp::Session::Inbound::MessageWriter).not_to have_received(:media_in)
  end

  it 'fetches a queued file through the inbox whose reference it carries, wherever the row is now' do
    message = create(:message, conversation: thread_in(first_row), account: account, inbox: first_inbox,
                               content_attributes: { described_class::DELIVERED_BY => second_inbox.id })
    job = Whatsapp::Session::MediaFetchJob.new

    expect(job.send(:delivering_channel, message, first_inbox.id)).to eq(first_inbox.channel)
    expect(job.send(:delivering_channel, message, nil)).to eq(second_inbox.channel)
  end

  it 'gives up a queued file whose issuing inbox is gone instead of asking another session' do
    message = create(:message, conversation: thread_in(first_row), account: account, inbox: first_inbox)
    job = Whatsapp::Session::MediaFetchJob.new

    expect(job.send(:delivering_channel, message, 0)).to be_nil
  end

  it 'queues a deferred file with the inbox recorded next to its reference' do
    message = create(:message, conversation: thread_in(first_row), account: account, inbox: first_inbox,
                               content_attributes: { 'pending_media' => { 'kind' => 'image' }, 'pending_media_inbox' => second_inbox.id })

    expect { Whatsapp::Session::HistoryMedia.enqueue(message) }
      .to have_enqueued_job(Whatsapp::Session::MediaFetchJob).with(message, { 'kind' => 'image' }, anything, second_inbox.id)
  end

  it 'queues a descriptor written before the inbox was kept with the inbox resolved now' do
    message = create(:message, conversation: thread_in(first_row), account: account, inbox: first_inbox,
                               content_attributes: { 'pending_media' => { 'kind' => 'image' } })

    expect { Whatsapp::Session::HistoryMedia.enqueue(message) }
      .to have_enqueued_job(Whatsapp::Session::MediaFetchJob).with(message, { 'kind' => 'image' }, anything, first_inbox.id)
  end

  it 'does not give up a file whose reference was replaced while the refused fetch ran' do
    message = create(:message, conversation: thread_in(first_row), account: account, inbox: first_inbox,
                               content_attributes: { 'pending_media' => { 'kind' => 'image', 'ref' => 'new' } })
    job = Whatsapp::Session::MediaFetchJob.new
    job.instance_variable_set(:@attempted, { 'kind' => 'image', 'ref' => 'old' })

    job.send(:give_up, message, 'expired')

    expect(message.reload.is_unsupported).to be_falsey
  end

  it 'records activity at most once a minute' do
    admission.record_activity!(at: Time.current)
    first = second_row.reload.group_last_activity_at

    admission.record_activity!(at: 30.seconds.from_now)

    expect(second_row.reload.group_last_activity_at).to eq(first)
  end
end
