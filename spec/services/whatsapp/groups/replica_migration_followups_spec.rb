require 'rails_helper'

# What the move to replicas (#1134) and its rollback left open at the end of their review (#1142).
describe Whatsapp::Groups::ReplicaMigration do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:group) { create(:contact, account: account, identifier: group_jid, group_type: :group, name: 'Equipe') }
  let(:author) { create(:contact, account: account, name: 'Autora', phone_number: '+5511912345678') }
  let(:admin) { create(:user, account: account, role: :administrator) }

  def member(inbox, enabled: true)
    ContactInbox.create!(inbox: inbox, contact: group, source_id: group_source_id, group_enabled: enabled)
  end

  def system_thread
    row = Whatsapp::Groups::SystemInbox.row_for!(group)
    Conversation.create!(account: account, inbox: row.inbox, contact: group, contact_inbox: row, group_type: :group)
  end

  def system_message(thread, at:, **attributes)
    message = build(:message, account: account, inbox: thread.inbox, conversation: thread, created_at: at, **attributes)
    message.save!(validate: false)
    message
  end

  def replica_message(replica, **attributes)
    message = build(:message, account: account, inbox: replica.inbox, conversation: replica, **attributes)
    message.save!(validate: false)
    message
  end

  def replicas = Conversation.group_replicas.where(contact_id: group.id).order(:inbox_id, :id)
  def replica_in(inbox) = replicas.find_by(inbox_id: inbox.id)
  def roll_back = Whatsapp::Groups::ReplicaMigration::Rollback.new.perform

  describe 'a reply queued before the cutover' do
    it 'fails the copy the agent sees too, so it can be sent again from the replica' do
      member(inbox_x)
      member(inbox_y)
      thread = system_thread
      queued = system_message(thread, at: 1.minute.ago, message_type: :outgoing, sender: admin, content: 'na fila', sent_via_inbox_id: inbox_x.id)
      described_class.new.perform
      copy = described_class.copies_of(queued).find_by!(conversation_id: replica_in(inbox_x).id)
      expect(copy).to be_outgoing

      Whatsapp::Groups::SendAsReplyJob.perform_now(queued.id)

      expect(copy.reload.status).to eq('failed')
      expect(copy.external_error).to eq(I18n.t('errors.whatsapp.group_thread_moved'))
      expect(queued.reload.status).to eq('failed')
    end
  end

  describe 'an inbox the group goes off in' do
    it 'gets no replica when it goes off while the history is copied' do
      member(inbox_x)
      member(inbox_y)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      # Turned off by an administrator in another transaction while the history is copied: what the
      # move reads once the copy is done, and on every attempt after it.
      turned_off = false
      allow_any_instance_of(Whatsapp::Groups::ReplicaMigration::Copier).to receive(:copy_history).and_wrap_original do |original| # rubocop:disable RSpec/AnyInstance
        original.call
        turned_off = true
      end
      allow(Whatsapp::Groups::UpgradeRestore::Audience).to receive(:visible_rows).and_wrap_original do |original|
        turned_off ? original.call.where.not(inbox_id: inbox_x.id) : original.call
      end

      described_class.new.perform

      expect(replicas.pluck(:inbox_id)).to eq([inbox_y.id])
      expect(Message.where(inbox_id: inbox_x.id, source_id: 'S1')).not_to exist
    end

    it 'gets nothing an older worker files later, and the others only what came after their filing boundary' do
      member(inbox_x)
      y_row = member(inbox_y)
      thread = system_thread
      system_message(thread, at: 2.hours.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      ContactInbox.where(inbox: inbox_x, contact: group).update_all(group_enabled: false) # rubocop:disable Rails/SkipsModelValidations
      y_row.update_columns(group_filed_since: 30.minutes.ago) # rubocop:disable Rails/SkipsModelValidations
      system_message(thread, at: 40.minutes.ago, source_id: 'LATE_OLD', sender: author)
      system_message(thread, at: 1.minute.ago, source_id: 'LATE_NEW', sender: author)

      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      expect(replica_in(inbox_x).messages.pluck(:source_id)).to eq(['S1'])
      expect(replica_in(inbox_y).messages.order(:id).pluck(:source_id)).to eq(%w[S1 LATE_NEW])
    end

    # A WhatsApp timestamp carries whole seconds, and the filing boundary is a clock reading
    # (Whatsapp::Groups::Admission#admits_history_at?).
    it 'takes what was sent in the second its filing boundary falls in' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 2.hours.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      second = 10.minutes.ago.change(usec: 0)
      ContactInbox.where(inbox: inbox_x, contact: group).update_all(group_filed_since: second + 0.5) # rubocop:disable Rails/SkipsModelValidations
      system_message(thread, at: second, source_id: 'SAME_SECOND', sender: author)

      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      expect(replica_in(inbox_x).messages.order(:id).pluck(:source_id)).to eq(%w[S1 SAME_SECOND])
    end
  end

  describe 'a group that moved with no conversation and got a replica since' do
    it 'catches up into that replica rather than opening a second one in the same inbox' do
      x_row = member(inbox_x)
      Whatsapp::Groups::SystemInbox.row_for!(group)
      described_class.new.perform
      live = Conversation.create!(account: account, inbox: inbox_x, contact: group, contact_inbox: x_row, group_type: :group)
      replica_message(live, source_id: 'NEW1', sender: author, message_type: :incoming)
      late = system_thread
      system_message(late, at: Time.current, source_id: 'OLD1', sender: author)

      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      expect(replicas.where(inbox_id: inbox_x.id).pluck(:id)).to eq([live.id])
      expect(live.messages.order(:id).pluck(:source_id)).to eq(%w[NEW1 OLD1])
    end

    it 'still opens the replica of another inbox the group is on in, which got none yet' do
      x_row = member(inbox_x)
      member(inbox_y)
      Whatsapp::Groups::SystemInbox.row_for!(group)
      described_class.new.perform
      live = Conversation.create!(account: account, inbox: inbox_x, contact: group, contact_inbox: x_row, group_type: :group)
      replica_message(live, source_id: 'NEW1', sender: author, message_type: :incoming)
      late = system_thread
      system_message(late, at: Time.current, source_id: 'OLD1', sender: author)

      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      expect(replicas.where(inbox_id: inbox_x.id).pluck(:id)).to eq([live.id])
      expect(live.messages.order(:id).pluck(:source_id)).to eq(%w[NEW1 OLD1])
      expect(replica_in(inbox_y).messages.pluck(:source_id)).to eq(%w[OLD1])
      recorded = WhatsappGroupReplicaMigration.find_by(group_contact_id: group.id).replica_conversation_ids
      expect(recorded).to contain_exactly(live.id, replica_in(inbox_y).id)
    end
  end

  describe 'an automation rule on a contact attribute called inbox_id' do
    it 'is left as it was' do
      member(inbox_x)
      system_thread
      system_inbox_id = Whatsapp::Groups::SystemInbox.find(account).id
      conditions = [{ 'attribute_key' => 'inbox_id', 'custom_attribute_type' => 'contact_attribute', 'filter_operator' => 'equal_to',
                      'values' => [system_inbox_id], 'query_operator' => nil }]
      rule = create(:automation_rule, account: account, event_name: 'conversation_created', active: true)
      rule.update_columns(conditions: conditions) # rubocop:disable Rails/SkipsModelValidations

      described_class.new.perform

      expect(rule.reload.read_attribute(:conditions)).to eq(conditions)
      expect(rule.active).to be(true)
    end
  end

  describe 'the hourly job with only the move to replicas pending' do
    it 'runs the move, not the legacy restore' do
      member(inbox_x)
      system_thread
      allow(Whatsapp::Groups::UpgradeRestore).to receive(:deferred?).and_return(false)

      Internal::TriggerHourlyScheduledItemsJob.perform_now

      expect(Whatsapp::Groups::UpgradeRestoreJob).not_to have_been_enqueued
      expect(Whatsapp::Groups::ReplicaMigrationJob).to have_been_enqueued
    end
  end

  describe 'a series left in the system conversation' do
    it 'stops, keeping its history, instead of failing an occurrence after another forever' do
      member(inbox_x)
      thread = system_thread
      described_class.new.perform
      series = build(:recurring_scheduled_message, account: account, inbox: thread.inbox, conversation: thread, author: admin, status: :active)
      series.save!(validate: false)
      due = build(:scheduled_message, account: account, inbox: thread.inbox, conversation: thread, author: admin, status: :pending,
                                      scheduled_at: 1.minute.ago, recurring_scheduled_message: series)
      due.save!(validate: false)

      ScheduledMessages::SendScheduledMessageJob.perform_now(due.id)

      expect(due.reload.status).to eq('failed')
      expect(series.reload.status).to eq('cancelled')
      expect(series.scheduled_messages.where(status: :pending)).to be_empty
      expect(Message.where(conversation_id: thread.id)).to be_empty
    end
  end

  describe 'rolling back' do
    it 'keeps a note written in a replica after the move with that inbox only' do
      member(inbox_x)
      member(inbox_y)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      replica_message(replica_in(inbox_x), private: true, message_type: :outgoing, sender: admin, content: 'só de X')

      roll_back

      expect(thread.messages.reload.where(content: 'só de X')).not_to exist
      kept = Message.find_by!(content: 'só de X')
      expect(kept.conversation.inbox_id).to eq(inbox_x.id)
      expect(kept.conversation.messages.pluck(:content)).to eq(['só de X'])
      expect(Conversation.group_replicas.where(contact_id: group.id)).to be_empty
    end

    it 'does not bring back the file of a migrated note deleted in a replica' do
      member(inbox_x)
      thread = system_thread
      note = build(:message, :with_attachment, account: account, inbox: thread.inbox, conversation: thread, private: true, message_type: :outgoing,
                                               sender: admin, content: 'nota com arquivo', created_at: 1.hour.ago)
      note.save!(validate: false)
      described_class.new.perform
      copy = replica_in(inbox_x).messages.find_by!(private: true)
      copy.update!(content: I18n.t('conversations.messages.deleted'), content_attributes: copy.content_attributes.merge(deleted: true))

      roll_back

      expect(note.reload.content_attributes['deleted']).to be(true)
      expect(note.attachments).to be_empty
    end

    it 'keeps a file a replica downloaded after the move for a message of the history' do
      member(inbox_x)
      thread = system_thread
      pending = system_message(thread, at: 1.hour.ago, source_id: 'MEDIA1', sender: author, content: nil)
      described_class.new.perform
      copy = replica_in(inbox_x).messages.find_by!(source_id: 'MEDIA1')
      file = copy.attachments.create!(account_id: account.id, file_type: :image,
                                      file: Rack::Test::UploadedFile.new(Rails.root.join('spec/assets/avatar.png'), 'image/png'))
      copy.group_message_content.update!(attachments_message_id: copy.id)

      roll_back

      expect(pending.reload.attachments.pluck(:id)).to eq([file.id])
    end

    it 'takes back a replica opened after the move with the date of an older message' do
      x_row = member(inbox_x)
      Whatsapp::Groups::SystemInbox.row_for!(group)
      described_class.new.perform
      imported = Conversation.create!(account: account, inbox: inbox_x, contact: group, contact_inbox: x_row, group_type: :group,
                                      created_at: 2.days.ago)
      replica_message(imported, source_id: 'H1', sender: author, message_type: :incoming, created_at: 2.days.ago)
      replica_message(imported, source_id: 'L1', sender: author, message_type: :incoming)

      roll_back

      system_rows = Message.where(inbox_id: Whatsapp::Groups::SystemInbox.find(account).id)
      expect(system_rows.order(:created_at).pluck(:source_id)).to eq(%w[H1 L1])
      expect(Conversation.exists?(imported.id)).to be(false)
    end

    it 'moves what hangs off a replica to the system conversation before deleting it' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      replica = replica_in(inbox_x)
      event = create(:reporting_event, account: account, inbox: inbox_x, conversation: replica, name: 'conversation_resolved')
      pin = ConversationPin.create!(account: account, conversation: replica, user: admin)
      participant = ConversationParticipant.new(account: account, conversation: replica, user: admin)
      participant.save!(validate: false)
      mention = Mention.new(account: account, conversation: replica, user: admin, mentioned_at: Time.current)
      mention.save!(validate: false)
      notification = create(:notification, account: account, user: admin, primary_actor: replica)

      roll_back

      expect(event.reload.conversation_id).to eq(thread.id)
      expect(pin.reload.conversation_id).to eq(thread.id)
      expect(participant.reload.conversation_id).to eq(thread.id)
      expect(mention.reload.conversation_id).to eq(thread.id)
      expect(notification.reload.primary_actor_id).to eq(thread.id)
      expect(Conversation.exists?(replica.id)).to be(false)
    end

    it 'files from the boundary the group was turned back on at' do
      x_row = member(inbox_x)
      system_thread
      Whatsapp::Groups::SystemInbox.row_for!(group).update_columns(group_filed_since: 2.days.ago) # rubocop:disable Rails/SkipsModelValidations
      described_class.new.perform
      back_on = 1.hour.ago
      x_row.reload.update_columns(group_filed_since: back_on) # rubocop:disable Rails/SkipsModelValidations

      roll_back

      expect(Whatsapp::Groups::SystemInbox.row_for!(group).group_filed_since.to_i).to eq(back_on.to_i)
    end

    it 'can be limited to some groups and accounts, leaving the others moved' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform

      Whatsapp::Groups::ReplicaMigration::Rollback.new(group_ids: [group.id + 1000], account_ids: [account.id + 1000]).perform

      expect(WhatsappGroupReplicaMigration.where(group_contact_id: group.id)).to exist
      expect(replica_in(inbox_x)).to be_present
    end
  end

  describe 'the load test of the move' do
    it 'moves and rolls back only the groups it seeds' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      existing = replica_in(inbox_x)
      seeded_id = '120363000000000077'
      seeded = create(:contact, account: account, identifier: "#{seeded_id}@g.us", group_type: :group, name: 'Sintético')
      ContactInbox.create!(inbox: inbox_y, contact: seeded, source_id: seeded_id, group_enabled: true)
      seeded_row = Whatsapp::Groups::SystemInbox.row_for!(seeded)
      Conversation.create!(account: account, inbox: seeded_row.inbox, contact: seeded, contact_inbox: seeded_row, group_type: :group)
      load_test = WhatsappGroupReplicaMigrationLoadTest.new
      allow(load_test).to receive_messages(seed_held_groups: [account, [{ contact: seeded, inboxes: [inbox_y] }]], analyze: nil, sizes: {},
                                           database_size: 0, start_probe: Thread.new { nil }, report: nil, stats: {})
      # Its timing hooks prepend to the move's classes for the rest of the process: not here.
      allow(load_test).to receive(:instrument_lock) do
        load_test.instance_variable_set(:@per_group, [])
        load_test.instance_variable_set(:@per_group_by_id, Hash.new(0.0))
      end

      load_test.run

      expect(Conversation.exists?(existing.id)).to be(true)
      expect(WhatsappGroupReplicaMigration.where(group_contact_id: group.id)).to exist
      expect(WhatsappGroupReplicaMigration.where(group_contact_id: seeded.id)).not_to exist
    end
  end
end
