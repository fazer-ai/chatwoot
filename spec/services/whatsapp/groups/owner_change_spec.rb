require 'rails_helper'

RSpec.describe Whatsapp::Groups::OwnerChange do
  include_context 'with a group in two inboxes'

  it 'syncs the roster of a group nobody owned yet, once' do
    described_class.new(contact_inbox: first_row).perform

    expect(first_row.reload).to be_group_owner
    expect(Contacts::SyncGroupJob).to have_received(:perform_later).with(group_contact, channel: first_inbox.channel, reroute: true).once
  end

  it 'queues no roster sync while groups are turned off' do
    with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') { described_class.new(contact_inbox: first_row).perform }

    expect(first_row.reload).to be_group_owner
    expect(Contacts::SyncGroupJob).not_to have_received(:perform_later)
  end

  # Nothing moves: the old thread keeps its history where it is, closed with a note, and the
  # group's next message opens a conversation in the new owner.
  it "closes the previous owner's thread with a note and leaves its history in place" do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row)
    message = create(:message, conversation: conversation, account: account, inbox: first_inbox)

    described_class.new(contact_inbox: second_row).perform

    expect(first_row.reload).to be_group_hidden
    expect(second_row.reload).to be_group_owner
    expect(conversation.reload).to have_attributes(status: 'resolved', inbox: first_inbox)
    expect(message.reload.inbox).to eq(first_inbox)
    note = conversation.messages.where(private: true).last
    expect(note.content).to eq(I18n.t('conversations.groups.owner_changed'))
    expect(second_inbox.conversations).to be_empty
    expect(Contacts::SyncGroupJob).not_to have_received(:perform_later)
  end

  it 'resolves the old thread without what an agent resolving it would trigger' do
    first_row.update!(group_role: :owner)
    thread_in(first_row)
    allow(ActionCableListener.instance).to receive(:conversation_status_changed).and_call_original

    expect { described_class.new(contact_inbox: second_row).perform }.not_to have_enqueued_job(EventDispatcherJob)
    expect(ActionCableListener.instance).to have_received(:conversation_status_changed)
  end

  # A message sent before the change and delivered after it is still filed once.
  it 'keeps the boundary of a group that was filed until the change' do
    since = 2.days.ago.change(usec: 0)
    first_row.update!(group_role: :owner, group_filed_since: since)

    described_class.new(contact_inbox: second_row).perform

    expect(second_row.reload.group_filed_since).to eq(since)
  end

  it 'starts a new boundary when the previous owner had left the group' do
    first_row.update!(group_role: :owner, group_filed_since: 2.days.ago)
    first_row.mark_group_left!

    freeze_time do
      described_class.new(contact_inbox: second_row).perform

      expect(second_row.reload.group_filed_since).to eq(Time.current)
    end
  end

  # The group is answered from its owner's conversation now, and a reply from the old number
  # would split it again.
  it 'stops the closed thread from sending to the group' do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row)
    queued = create(:message, conversation: conversation, account: account, inbox: first_inbox, message_type: :outgoing, content: 'oi')

    described_class.new(contact_inbox: second_row).perform
    Whatsapp::SendOnWhatsappService.new(message: queued.reload).perform

    expect(conversation.reload.can_reply?).to be(false)
    expect(queued.reload).to have_attributes(status: 'failed', external_error: I18n.t('errors.whatsapp.group_not_shown_here'))
  end

  # The provider addresses the group by the contact, so a thread the API opened for it is a
  # group thread here too, whatever its own type says.
  it 'stops a thread the API opened for the group in the former owner from sending' do
    first_row.update!(group_role: :owner)
    described_class.new(contact_inbox: second_row).perform
    api_thread = create(:conversation, account: account, inbox: first_inbox, contact: group_contact, contact_inbox: first_row)
    api_thread.update_columns(group_type: :individual) # rubocop:disable Rails/SkipsModelValidations

    expect(api_thread.reload.can_reply?).to be(false)
  end

  it 'stops a Baileys send whose group changed owner while it waited for the send lock' do
    first_row.update!(group_role: :owner)
    queued = create(:message, conversation: thread_in(first_row), account: account, inbox: first_inbox, message_type: :outgoing, content: 'oi')
    service = Whatsapp::SendOnWhatsappService.new(message: queued)
    allow(service).to receive(:with_baileys_channel_lock_on_outgoing_message).and_wrap_original do |original, *args, &block|
      described_class.new(contact_inbox: second_row).perform
      original.call(*args, &block)
    end
    allow_any_instance_of(Channel::Whatsapp).to receive(:send_message) # rubocop:disable RSpec/AnyInstance

    service.perform

    expect(queued.reload).to have_attributes(status: 'failed', external_error: I18n.t('errors.whatsapp.group_not_shown_here'))
  end

  # A change another worker committed while the send waited does not clear this job's query
  # cache, so the recheck after the wait has to read past it. Written with the raw connection
  # here, which is what leaves the cache alone, as another worker's commit does.
  it 'stops a waiting Baileys send even when the job reads through its query cache' do
    first_row.update!(group_role: :owner)
    queued = create(:message, conversation: thread_in(first_row), account: account, inbox: first_inbox, message_type: :outgoing, content: 'oi')
    service = Whatsapp::SendOnWhatsappService.new(message: queued)
    allow(service).to receive(:with_baileys_channel_lock_on_outgoing_message).and_wrap_original do |original, *args, &block|
      raw = ActiveRecord::Base.connection.raw_connection
      raw.exec("UPDATE contact_inboxes SET group_role = 0 WHERE id = #{first_row.id}")
      raw.exec("UPDATE contact_inboxes SET group_role = 1 WHERE id = #{second_row.id}")
      original.call(*args, &block)
    end
    allow_any_instance_of(Channel::Whatsapp).to receive(:send_message) # rubocop:disable RSpec/AnyInstance

    ActiveRecord::Base.cache { service.perform }

    expect(queued.reload.status).to eq('failed')
  end

  # Blocking the group keeps its owner row, so the recheck has to read the block too, past the
  # contact the job loaded before the wait.
  it 'stops a waiting Baileys send when the group is blocked meanwhile' do
    first_row.update!(group_role: :owner)
    queued = create(:message, conversation: thread_in(first_row), account: account, inbox: first_inbox, message_type: :outgoing, content: 'oi')
    service = Whatsapp::SendOnWhatsappService.new(message: queued)
    allow(service).to receive(:with_baileys_channel_lock_on_outgoing_message).and_wrap_original do |original, *args, &block|
      ActiveRecord::Base.connection.raw_connection.exec("UPDATE contacts SET blocked = true WHERE id = #{group_contact.id}")
      original.call(*args, &block)
    end
    allow_any_instance_of(Channel::Whatsapp).to receive(:send_message) # rubocop:disable RSpec/AnyInstance

    ActiveRecord::Base.cache { service.perform }

    expect(queued.reload.status).to eq('failed')
  end

  it 'retries under the new owner when the owner changed before its lock was held' do
    first_row.update!(group_role: :owner)
    attempts = 0
    allow(Whatsapp::Groups::Admission).to receive(:locked_owner).and_wrap_original do |original, expected, contact, &block|
      attempts += 1
      if attempts == 1
        expected.update!(group_role: :hidden)
        second_row.update!(group_role: :owner)
      end
      original.call(expected, contact, &block)
    end

    described_class.new(contact_inbox: first_row).perform

    expect(attempts).to eq(2)
    expect(first_row.reload).to be_group_owner
    expect(second_row.reload).to be_group_hidden
  end

  it 'starts a new boundary when an owner that had left comes back' do
    first_row.update!(group_role: :owner, group_filed_since: 2.days.ago)
    first_row.mark_group_left!

    freeze_time do
      first_row.mark_group_rejoined!

      expect(first_row.reload.group_filed_since).to eq(Time.current)
    end
  end

  it 'refuses an inbox whose number left the group' do
    first_row.mark_group_left!

    expect { described_class.new(contact_inbox: first_row).perform }.to raise_error(Whatsapp::Groups::OwnerChange::NotAMember)
    expect(first_row.reload).to be_group_hidden
  end

  it 'refuses an inbox whose provider does not handle groups' do
    second_inbox.channel.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations

    expect { described_class.new(contact_inbox: second_row.reload).perform }.to raise_error(Whatsapp::Groups::OwnerChange::NotAMember)
    expect(second_row.reload).to be_group_hidden
  end

  it 'refuses a contact that is not a group' do
    person = create(:contact, account: account)
    row = create(:contact_inbox, contact: person, inbox: first_inbox)

    expect { described_class.new(contact_inbox: row).perform }.to raise_error(Whatsapp::Groups::OwnerChange::NotAGroup)
  end
end
