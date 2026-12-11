require 'rails_helper'

# An installation that used WhatsApp groups before their one conversation per account (#1050) keeps
# them across the upgrade: each group is turned on where it was in use, and the history each real
# inbox held for it is moved into the group's one conversation in the system inbox (#1083).
RSpec.describe Whatsapp::Groups::UpgradeRestore do
  include_context 'with a group in two inboxes'
  include_context 'with groups filed as the system inbox release did'

  let(:agent) { create(:user, account: account, role: :agent) }
  let(:participant) { create(:contact, account: account, name: 'Participante', phone_number: '+5511988887777') }

  before { create(:inbox_member, user: agent, inbox: first_inbox) }

  def restore = described_class.new.perform
  def visible(user) = Conversations::PermissionFilterService.new(account.conversations, user, account).perform
  def system_inbox = Whatsapp::Groups::SystemInbox.find(account)
  def group_threads = Conversation.where(contact_id: group_contact.id).group_type_group

  def message_in(conversation, **attrs)
    create(:message, account: account, inbox: conversation.inbox, conversation: conversation, **attrs)
  end

  it 'leaves an installation that never used groups alone' do
    restore

    expect(system_inbox).to be_nil
    expect(ContactInbox.group_enabled).to be_empty
  end

  context 'when a group still has its conversations in the real inboxes' do
    let!(:first_thread) { thread_in(first_row, last_activity_at: 2.days.ago) }
    let!(:second_thread) { thread_in(second_row, last_activity_at: 1.day.ago) }
    # The same WhatsApp message, delivered to both numbers, was stored once per inbox.
    let!(:first_copy) do
      message_in(first_thread, source_id: 'WA-1', sender: participant, content: 'bom dia', created_at: 3.days.ago)
    end
    let!(:second_copy) do
      message_in(second_thread, source_id: 'WA-1', sender: participant, content: 'bom dia', created_at: 3.days.ago)
    end
    let!(:reply) do
      message_in(second_thread, source_id: 'WA-2', message_type: :outgoing, sender: agent, content: 'oi', created_at: 2.days.ago)
    end
    let!(:photo) do
      create(:message, :with_attachment, account: account, inbox: first_inbox, conversation: first_thread, source_id: 'WA-3',
                                         sender: participant, created_at: 36.hours.ago)
    end
    let!(:note) do
      message_in(first_thread, message_type: :outgoing, private: true, sender: agent, content: 'nota interna', created_at: 30.hours.ago)
    end

    it 'turns the group on in every inbox that held it, as the Groups tab switch does' do
      restore

      expect(first_row.reload).to be_group_enabled
      expect(second_row.reload).to be_group_enabled
      expect(Whatsapp::Groups::Admission.kept?(group_contact)).to be(true)
      expect(Contacts::SyncGroupJob).to have_received(:perform_later).with(group_contact, channel: first_inbox.channel, reroute: true)
    end

    it 'moves the history into one conversation in the system inbox, which nobody sees (#1138)' do
      restore

      expect(group_threads.where.not(inbox_id: system_inbox.id)).to be_empty
      thread = group_threads.sole
      expect(thread.inbox).to eq(system_inbox)
      expect(thread.contact_inbox).to eq(Whatsapp::Groups::SystemInbox.row_for(group_contact))
      expect(visible(agent)).not_to include(thread)
      expect(visible(create(:user, account: account, role: :administrator))).not_to include(thread)
      expect(first_inbox.conversations.group_type_group).to be_empty
    end

    it 'keeps each WhatsApp message once, with its content, file, author and time' do
      restore

      messages = group_threads.sole.messages.reorder(:created_at)
      expect(messages.where(source_id: 'WA-1').count).to eq(1)
      expect(messages.map(&:source_id)).to eq(['WA-1', 'WA-2', 'WA-3', nil])
      kept = messages.find_by(source_id: 'WA-1')
      expect([first_copy.id, second_copy.id]).to include(kept.id)
      expect([kept.sender, kept.content, kept.created_at.to_i]).to eq([participant, 'bom dia', first_copy.created_at.to_i])
      expect(messages.find(photo.id).attachments.sole.file).to be_attached
      expect(messages.where(private: true).sole.content).to eq('nota interna')
      expect(messages.map(&:inbox_id).uniq).to eq([system_inbox.id])
    end

    it 'marks what a number of the account sent with the inbox it went out through' do
      restore

      expect(reply.reload.sent_via_inbox_id).to eq(second_inbox.id)
      expect(reply.sender).to eq(agent)
      expect(note.reload.sent_via_inbox_id).to be_nil
      expect(Message.where(source_id: 'WA-1').pluck(:sent_via_inbox_id)).to eq([nil])
    end

    it 'changes nothing run again' do
      restore
      snapshot = lambda do
        [group_threads.pluck(:id, :inbox_id), Message.where(conversation_id: group_threads.select(:id)).order(:id).pluck(:id, :conversation_id)]
      end
      before = snapshot.call

      restore

      expect(snapshot.call).to eq(before)
    end
  end

  it 'merges the history into the group conversation the upgrade already opened, in the order it happened' do
    old_thread = thread_in(first_row, last_activity_at: 2.days.ago)
    message_in(old_thread, source_id: 'OLD', sender: participant, created_at: 2.days.ago)
    resolution = create(:reporting_event, account: account, inbox: first_inbox, conversation: old_thread, name: 'conversation_resolved')
    # Turned on by hand after the upgrade, which opened the group's conversation in the system inbox.
    Whatsapp::Groups::Enable.new(contact_inbox: second_row).perform
    current = system_thread
    message_in(current, source_id: 'NEW', sender: participant, created_at: 1.hour.ago)

    restore

    expect(group_threads.sole).to eq(current)
    expect(current.messages.reorder(:created_at).pluck(:source_id)).to eq(%w[OLD NEW])
    # Still counted for the inbox that resolved it.
    expect([resolution.reload.conversation_id, resolution.inbox_id]).to eq([current.id, first_inbox.id])
    expect(first_row.reload).to be_group_enabled
  end

  it 'leaves off a group an administrator turned off after the upgrade, and still moves its history' do
    Whatsapp::Groups::Enable.new(contact_inbox: first_row).perform
    travel(1.minute) { Whatsapp::Groups::Disable.new(contact_inbox: first_row).perform }
    old_thread = thread_in(first_row)
    message_in(old_thread, source_id: 'OLD', sender: participant)

    restore

    expect(first_row.reload).not_to be_group_enabled
    expect(group_threads.where(inbox_id: first_inbox.id)).to be_empty
    expect(group_threads.sole.messages.pluck(:source_id)).to eq(['OLD'])
  end

  it 'turns on a group the owner model had hidden before the upgrade when the inbox still holds its conversation' do
    first_row.update!(group_hidden_at: 1.week.ago)
    message_in(thread_in(first_row), source_id: 'OLD', sender: participant)

    restore

    expect(first_row.reload).to be_group_enabled
  end

  it 'does not turn on a group the number left, and still moves its history' do
    message_in(thread_in(second_row), source_id: 'LEFT', sender: participant)
    second_row.update!(group_left_at: 1.day.ago)

    restore

    expect(second_row.reload).not_to be_group_enabled
    expect(group_threads.where.not(inbox_id: system_inbox.id)).to be_empty
    expect(group_threads.sole.messages.pluck(:source_id)).to eq(['LEFT'])
  end

  it 'completes a group the upgrade migration kept on in an inbox that only answered it, with no conversation there' do
    # What the migration leaves for a `reply` membership: on, and no system inbox yet.
    second_row.update_columns(group_enabled: true) # rubocop:disable Rails/SkipsModelValidations

    restore

    expect(second_row.reload).to be_group_enabled
    expect(first_row.reload).not_to be_group_enabled
    expect(Whatsapp::Groups::Admission.kept?(group_contact)).to be(true)
    expect(Whatsapp::Groups::SystemInbox.row_for(group_contact).group_filed_since).to be_within(5.seconds).of(Time.current)
  end

  it 'keeps filing the group from where the owner model filed it, so a message delivered late across the deploy is kept' do
    first_row.update_columns(group_filed_since: 2.hours.ago) # rubocop:disable Rails/SkipsModelValidations
    thread_in(first_row, last_activity_at: 1.hour.ago)

    restore

    expect(Whatsapp::Groups::SystemInbox.row_for(group_contact).group_filed_since).to be_within(1.second).of(2.hours.ago)
  end

  it 'keeps filing a group the per-inbox model filed with no boundary from its last activity' do
    thread_in(first_row, last_activity_at: 3.hours.ago)

    restore

    expect(Whatsapp::Groups::SystemInbox.row_for(group_contact).group_filed_since).to be_within(1.second).of(3.hours.ago)
  end

  it 'still completes a group the migration kept on in an inbox with no conversation when the first run stopped half way' do
    second_row.update_columns(group_enabled: true) # rubocop:disable Rails/SkipsModelValidations
    allow(Whatsapp::Groups::SystemInbox).to receive(:under_group_lock).and_raise(Whatsapp::Session::Inbound::Locks::Busy)
    expect { restore }.to raise_error(described_class::Incomplete)
    allow(Whatsapp::Groups::SystemInbox).to receive(:under_group_lock).and_call_original

    restore

    expect(second_row.reload).to be_group_enabled
    expect(Whatsapp::Groups::Admission.kept?(group_contact)).to be(true)
  end

  # Bug: the assignee sweep ran over a group whose restore had just failed, against an audience still
  # missing the inbox the retry turns on, and released an assignee the retry would have kept.
  it 'keeps the assignee of a group that could not be restored' do
    stranger = create(:user, account: account, role: :agent)
    thread = Conversation.create!(account: account, inbox: Whatsapp::Groups::SystemInbox.for!(account), contact: group_contact,
                                  contact_inbox: Whatsapp::Groups::SystemInbox.row_for!(group_contact), group_type: :group)
    thread.update_columns(assignee_id: stranger.id) # rubocop:disable Rails/SkipsModelValidations
    thread_in(first_row, last_activity_at: 1.hour.ago)
    allow(Whatsapp::Groups::SystemInbox).to receive(:under_group_lock).and_raise(Whatsapp::Session::Inbound::Locks::Busy)

    expect { restore }.to raise_error(described_class::Incomplete)
    expect(thread.reload.assignee).to eq(stranger)
  end

  it 'stores what another number of the account wrote, received as a participant by this one, as sent through that number' do
    second_inbox.channel.update_columns(phone_number: '+5511977776666') # rubocop:disable Rails/SkipsModelValidations
    second_number = create(:contact, account: account, phone_number: '+5511977776666')
    message_in(thread_in(first_row), source_id: 'FROM-SECOND', sender: second_number, created_at: 1.day.ago)

    restore

    moved = group_threads.sole.messages.find_by(source_id: 'FROM-SECOND')
    expect(moved).to be_outgoing
    expect(moved.sent_via_inbox_id).to eq(second_inbox.id)
    expect(moved.content_attributes['external_echo']).to be(true)
  end

  # Bug: a moved message named no inbox, so a file still to come was asked of the group's first
  # inbox (Whatsapp::Groups::Admission.media_channel), whose session never issued its reference.
  context 'when a received file had not come yet' do
    let!(:waiting) do
      thread_in(first_row, last_activity_at: 2.days.ago)
      message_in(thread_in(second_row, last_activity_at: 1.day.ago), source_id: 'WA-F', sender: participant, content: nil, created_at: 1.hour.ago)
    end

    it 'fetches it through the session of the inbox that received it' do
      restore

      expect(waiting.reload.inbox).to eq(system_inbox)
      expect(Whatsapp::Groups::Admission.media_channel(waiting)).to eq(second_inbox.channel)
    end

    it 'keeps a pending history file in the drain of the inbox that imported it' do
      waiting.update!(content_attributes: { 'history_media' => true })

      restore

      expect(Message.history_media_of(second_inbox).history_media_pending).to include(waiting)
      expect(Message.history_media_of(first_inbox).history_media_pending).not_to include(waiting)
    end
  end

  # Bug: the attributes were rewritten in SQL through jsonb, which Postgres prints in another form
  # than Rails, so the message read as changed and every `with_lock` on it raised (a file download,
  # an edit, a revoke).
  context 'when the moved messages are read back' do
    let!(:thread) { thread_in(first_row) }

    it 'leaves a received message unchanged as Rails reads it' do
      received = message_in(thread, source_id: 'WA-L', sender: participant, content: 'recebida',
                                    content_attributes: { 'in_reply_to_external_id' => 'X<1>', 'is_edited' => false })

      restore

      read = Message.find(received.id).tap(&:content_attributes)
      expect(read).not_to be_changed
      expect { read.with_lock { nil } }.not_to raise_error
    end

    it 'leaves a message another number of the account wrote unchanged as Rails reads it' do
      second_inbox.channel.update_columns(phone_number: '+5511977776666') # rubocop:disable Rails/SkipsModelValidations
      second_number = create(:contact, account: account, phone_number: '+5511977776666')
      echoed = message_in(thread, source_id: 'WA-E', sender: second_number, content_attributes: { 'in_reply_to_external_id' => 'Y&2' })

      restore

      read = Message.find(echoed.id).tap(&:content_attributes)
      expect(read).to be_outgoing
      expect(read).not_to be_changed
    end
  end

  it 'points a reply at the copy kept of the message it quoted' do
    first_thread = thread_in(first_row, last_activity_at: 2.days.ago)
    second_thread = thread_in(second_row, last_activity_at: 1.day.ago)
    message_in(first_thread, source_id: 'Q', sender: participant, created_at: 3.days.ago)
    quoted = message_in(second_thread, source_id: 'Q', sender: participant, created_at: 3.days.ago)
    answer = message_in(second_thread, source_id: 'A', sender: participant, created_at: 2.days.ago,
                                       content_attributes: { in_reply_to: quoted.id, in_reply_to_external_id: 'Q' })

    restore

    kept = group_threads.sole.messages.find_by(source_id: 'Q')
    expect(answer.reload.content_attributes['in_reply_to']).to eq(kept.id)
  end

  it 'keeps the copy a number of the account sent over the one another number stored as received' do
    first_thread = thread_in(first_row, last_activity_at: 2.days.ago)
    second_thread = thread_in(second_row, last_activity_at: 1.day.ago)
    # Stored first, by the other number, under a participant it cannot tell is the account's.
    message_in(second_thread, source_id: 'SENT', sender: participant, created_at: 2.days.ago)
    sent = message_in(first_thread, source_id: 'SENT', message_type: :outgoing, sender: nil, created_at: 2.days.ago)

    restore

    expect(Message.where(source_id: 'SENT').pluck(:id, :sent_via_inbox_id)).to eq([[sent.id, first_inbox.id]])
  end

  it 'moves a message scheduled in a real inbox to the group conversation, to go out through that number' do
    old_thread = thread_in(first_row)
    scheduled = create(:scheduled_message, account: account, inbox: first_inbox, conversation: old_thread, author: agent,
                                           scheduled_at: 1.day.from_now)

    restore

    expect(scheduled.reload.conversation).to eq(group_threads.sole)
    expect(scheduled.sent_via_inbox_id).to eq(first_inbox.id)
  end

  it 'makes the most recently active thread the group conversation, as it was' do
    thread_in(first_row, status: :resolved, last_activity_at: 3.days.ago)
    newest = thread_in(second_row, last_activity_at: 1.hour.ago)
    newest.update!(assignee: agent)

    restore

    expect(group_threads.sole).to eq(newest)
    expect(newest.reload).to have_attributes(status: 'open', assignee: agent, inbox: system_inbox)
  end

  # Since #1138 nobody sees a conversation of the system inbox, administrators included.
  it 'tells no open dashboard about the group conversation that now holds the history of a group nobody has on' do
    create(:user, account: account, role: :administrator)
    thread_in(second_row)
    second_row.update!(group_left_at: 1.day.ago)

    restore

    expect(group_threads.sole.inbox).to eq(system_inbox)
    expect(ActionCableBroadcastJob).not_to have_been_enqueued
      .with(anything, 'conversation.updated', hash_including(id: group_threads.sole.display_id))
  end

  it 'removes the file of a spare copy along with it' do
    first_thread = thread_in(first_row, last_activity_at: 2.days.ago)
    second_thread = thread_in(second_row, last_activity_at: 1.day.ago)
    create(:message, :with_attachment, account: account, inbox: first_inbox, conversation: first_thread, source_id: 'PIC', sender: participant)
    create(:message, :with_attachment, account: account, inbox: second_inbox, conversation: second_thread, source_id: 'PIC', sender: participant)

    restore

    expect(Attachment.where(message_id: Message.where(source_id: 'PIC').select(:id)).count).to eq(1)
    expect(Attachment.count).to eq(1)
  end

  context 'when an administrator already turned the group on by hand and its conversation is being worked' do
    let(:other_agent) { create(:user, account: account, role: :agent).tap { |user| create(:inbox_member, user: user, inbox: first_inbox) } }
    # A conversation's assignee has to be in its team.
    let(:system_team) { create(:team, account: account).tap { |team| create(:team_member, team: team, user: agent) } }
    let!(:current) do
      Whatsapp::Groups::Enable.new(contact_inbox: first_row).perform
      Whatsapp::Groups::Enable.new(contact_inbox: second_row).perform
      system_thread.tap do |thread|
        thread.update!(assignee: agent, team: system_team, label_list: %w[novo], custom_attributes: { 'etapa' => 'nova', 'canal' => 'grupo' })
      end
    end
    let!(:old_open) do
      thread_in(first_row, last_activity_at: 2.days.ago).tap do |thread|
        thread.update!(assignee: other_agent, label_list: %w[antigo], custom_attributes: { 'etapa' => 'antiga', 'origem' => 'campanha' })
        message_in(thread, message_type: :outgoing, private: true, sender: other_agent, content: 'nota antiga', created_at: 2.days.ago)
        create(:conversation_participant, account: account, conversation: thread, user: other_agent)
        create(:mention, account: account, conversation: thread, user: other_agent)
      end
    end
    let!(:old_resolved) { thread_in(second_row, status: :resolved, last_activity_at: 3.days.ago).tap { |t| t.update!(label_list: %w[vip]) } }

    it 'moves the history into the conversation being worked, keeping its assignee, team and attributes, and taking the rest' do
      restore

      expect(group_threads.sole).to eq(current)
      current.reload
      expect([current.label_list.sort, current.cached_label_list.split(', ').sort]).to eq([%w[antigo novo vip]] * 2)
      expect([current.assignee, current.team, current.status]).to eq([agent, system_team, 'open'])
      expect(current.custom_attributes).to eq('etapa' => 'nova', 'canal' => 'grupo', 'origem' => 'campanha')
      expect(current.messages.where(private: true).pluck(:content)).to eq(['nota antiga'])
      expect(current.conversation_participants.pluck(:user_id)).to include(other_agent.id)
      expect(current.mentions.pluck(:user_id)).to eq([other_agent.id])
    end

    it 'takes the assignee, the team and the open status of the old open conversation when the group conversation has none' do
      old_team = create(:team, account: account)
      create(:team_member, team: old_team, user: other_agent)
      old_open.update!(team: old_team)
      current.update!(assignee: nil, team: nil, status: :resolved)

      restore

      expect(current.reload).to have_attributes(assignee: other_agent, team: old_team, status: 'open')
    end

    # The conversation the group keeps is in the system inbox, where nothing is answered since #1138:
    # the replica migration moves the group next.
    it 'leaves no old conversation behind, and nothing answerable in the system inbox' do
      expect(Whatsapp::Groups::SendAs.reply_open(old_open)).to be(false)

      restore

      expect(Conversation.exists?(old_open.id)).to be(false)
      expect(Conversation.exists?(old_resolved.id)).to be(false)
      expect(Whatsapp::Groups::SendAs.reply_open(current.reload)).to be(false)
    end
  end

  # Bug: with no conversation in the system inbox yet, the old one of an inbox the group was turned
  # off in became the group's, notes included, while another inbox's agents saw the group.
  it 'keeps the notes of an inbox the group is off in out of the conversation another inbox sees' do
    Whatsapp::Groups::Enable.new(contact_inbox: second_row).perform
    first_row.update!(group_hidden_at: 1.minute.from_now)
    thread = thread_in(first_row)
    received = message_in(thread, source_id: 'WA-A', sender: participant, content: 'no grupo')
    note = message_in(thread, message_type: :outgoing, private: true, sender: agent, content: 'nota de A')

    restore

    expect(group_threads.where(inbox_id: system_inbox.id).sole.messages).to contain_exactly(received)
    expect(note.reload.inbox).to eq(first_inbox)
  end

  # Bug: a number that left the group still counted as one the group is on in, its notes going to
  # the agents of the inboxes still in it.
  it 'keeps the notes of a number that left the group out of the group conversation' do
    Whatsapp::Groups::Enable.new(contact_inbox: first_row).perform
    Whatsapp::Groups::Enable.new(contact_inbox: second_row).perform
    system_thread
    first_row.update!(group_left_at: Time.current)
    note = message_in(thread_in(first_row), message_type: :outgoing, private: true, sender: agent, content: 'nota de quem saiu')

    restore

    expect(note.reload.inbox).to eq(first_inbox)
  end

  # Bug: an old copy whose download had failed was kept over the one still waiting for its file, and
  # the file could no longer be fetched.
  context 'when one copy of a history file failed to download and another is still waiting for it' do
    let(:descriptor) { Whatsapp::Session::Model::Content::Media.new(kind: 'image', mime: 'image/jpeg').to_h }

    before do
      old = { 'media_unavailable' => true, 'pending_media' => descriptor }
      message_in(thread_in(first_row, last_activity_at: 2.days.ago), source_id: 'WA-H', sender: participant, content: nil, content_attributes: old)
      waiting = { 'history_media' => true, 'pending_media' => descriptor }
      message_in(thread_in(second_row, last_activity_at: 1.day.ago), source_id: 'WA-H', sender: participant, content: nil,
                                                                     content_attributes: waiting)
    end

    it 'keeps the file waiting, fetched through the inbox that was given its reference' do
      restore

      kept = Message.find_by(source_id: 'WA-H')
      expect(Whatsapp::Session::HistoryMedia.pending?(kept)).to be(true)
      expect(Whatsapp::Session::HistoryMedia.consent_inbox(kept)).to eq(second_inbox)
    end

    it 'leaves the drain of that inbox pointing at a copy that is still there' do
      queue = Whatsapp::Session::HistoryMedia.queue_key(second_inbox)
      Redis::Alfred.zadd(queue, 1, Message.where(source_id: 'WA-H').maximum(:id))

      restore

      expect(Redis::Alfred.zrangebyscore(queue, '-inf', '+inf').map(&:to_i)).to eq([Message.find_by(source_id: 'WA-H').id])
    end
  end

  # Bug: with groups off only an administrator sees a group's conversation, so moving the history
  # took it away from the agents who read it in their inbox before the upgrade.
  context 'when WhatsApp groups are off' do
    around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') { example.run } }

    it 'leaves the history where it is, and restores it once groups are on' do
      thread = thread_in(first_row)

      restore

      expect(thread.reload.inbox).to eq(first_inbox)
      expect(described_class).to be_deferred

      with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { Internal::TriggerHourlyScheduledItemsJob.perform_now }
      with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { perform_enqueued_jobs(only: Whatsapp::Groups::UpgradeRestoreJob) }

      # Restored into the system inbox, then moved on to replicas in the same run (#1134).
      expect(Conversation.where(contact_id: group_contact.id, inbox: system_inbox).count).to eq(1)
      expect(WhatsappGroupReplicaMigration.find_by!(group_contact_id: group_contact.id).replica_conversation_ids).to be_present
      expect(described_class).not_to be_deferred
    end
  end

  it 'fails where it is seen when a group could not be restored, after trying the others' do
    other_group = create(:contact, account: account, identifier: ['120363000000000010', 'g.us'].join('@'), group_type: :group)
    other_row = create(:contact_inbox, contact: other_group, inbox: first_inbox, source_id: '120363000000000010')
    create(:conversation, account: account, inbox: first_inbox, contact: other_group, contact_inbox: other_row, group_type: :group)
    thread_in(first_row)
    allow(Whatsapp::Groups::HistoryMerge).to receive(:new).and_call_original
    allow(Whatsapp::Groups::HistoryMerge).to receive(:new).with(group_contact).and_raise(ActiveRecord::StatementInvalid, 'boom')

    expect { restore }.to raise_error(described_class::Incomplete, /#{group_contact.id}/)
    expect(other_row.reload).to be_group_enabled
    expect(Conversation.where(contact_id: other_group.id).sole.inbox).to eq(system_inbox)
  end
end
