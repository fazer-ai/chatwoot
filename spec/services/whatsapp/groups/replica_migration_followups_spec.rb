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
                                           database_size: 0, start_probe: instance_double(Thread, join: nil), report: nil, stats: {})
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

  # Review round 2 of #1143.
  describe 'rolling back, the cases review found' do
    def attach(message)
      message.attachments.create!(account_id: account.id, file_type: :image,
                                  file: Rack::Test::UploadedFile.new(Rails.root.join('spec/assets/avatar.png'), 'image/png'))
    end

    it 'keeps a note an integration wrote with an external id in its replica, out of the shared thread' do
      member(inbox_x)
      member(inbox_y)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      replica_message(replica_in(inbox_x), private: true, message_type: :outgoing, sender: admin, content: 'nota da integração', source_id: 'EXT1')

      roll_back

      expect(thread.messages.reload.where(content: 'nota da integração')).not_to exist
      expect(Message.find_by!(content: 'nota da integração').conversation.inbox_id).to eq(inbox_x.id)
    end

    it 'keeps a note written in a replica between a move with no conversation and the move again' do
      x_row = member(inbox_x)
      Whatsapp::Groups::SystemInbox.row_for!(group)
      described_class.new.perform
      live = Conversation.create!(account: account, inbox: inbox_x, contact: group, contact_inbox: x_row, group_type: :group)
      replica_message(live, private: true, message_type: :outgoing, sender: admin, content: 'entre as duas')
      travel 1.minute do
        system_message(system_thread, at: Time.current, source_id: 'OLD1', sender: author)
        Whatsapp::Groups::ReplicaCatchUpJob.perform_now
      end

      roll_back

      expect(Message.find_by!(content: 'entre as duas').conversation_id).to eq(live.id)
    end

    it 'gives back the file a newer worker filed with a message an older one filed without it' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      live = replica_message(replica_in(inbox_x), source_id: 'MEDIA2', sender: author, message_type: :incoming, content: nil)
      file = attach(live)
      system_message(thread, at: Time.current, source_id: 'MEDIA2', sender: author, content: nil)
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      rows = Message.where(conversation_id: thread.id, source_id: 'MEDIA2')
      expect(rows.count).to eq(1)
      expect(Attachment.where(message_id: rows.select(:id)).pluck(:id)).to eq([file.id])
    end

    it 'points what hangs off a replica message at its system row' do
      member(inbox_x)
      thread = system_thread
      origin = system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      copy = replica_in(inbox_x).messages.find_by!(source_id: 'S1')
      survey = replica_message(replica_in(inbox_x), message_type: :template, content_type: 'input_csat', sender: nil)
      response = create(:csat_survey_response, account: account, conversation: replica_in(inbox_x), message: survey, contact: author)
      notification = create(:notification, account: account, user: admin, primary_actor: replica_in(inbox_x), secondary_actor: copy)

      roll_back

      expect(response.reload.message.conversation_id).to eq(thread.id)
      expect(notification.reload.secondary_actor_id).to eq(origin.id)
    end

    it 'restores on the system row a reply retried and sent through a replica' do
      member(inbox_x)
      thread = system_thread
      queued = system_message(thread, at: 1.hour.ago, message_type: :outgoing, sender: admin, content: 'resposta', status: :failed)
      described_class.new.perform
      copy = described_class.copies_of(queued).first
      attributes = copy.content_attributes.slice(*Api::V1::Accounts::Conversations::MessagesController::RETRY_KEPT_CONTENT_ATTRIBUTES)
      expect(attributes).to include(Whatsapp::Groups::ReplicaMigration::Copier::MIGRATED_FROM => queued.id)
      copy.update_columns(source_id: 'SENT1', status: Message.statuses[:sent], content_attributes: attributes, updated_at: 1.minute.from_now) # rubocop:disable Rails/SkipsModelValidations

      roll_back

      expect(queued.reload).to have_attributes(source_id: 'SENT1', status: 'sent')
      expect(thread.messages.where(source_id: 'SENT1').count).to eq(1)
    end
  end

  describe 'catching up, the cases review found' do
    it 'reuses a replica a history import dated before the first move' do
      x_row = member(inbox_x)
      Whatsapp::Groups::SystemInbox.row_for!(group)
      described_class.new.perform
      imported = Conversation.create!(account: account, inbox: inbox_x, contact: group, contact_inbox: x_row, group_type: :group,
                                      created_at: 2.days.ago)
      system_message(system_thread, at: Time.current, source_id: 'OLD1', sender: author)

      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      expect(replicas.where(inbox_id: inbox_x.id).pluck(:id)).to eq([imported.id])
    end

    it 'moving again, gives an inbox only what came after its filing boundary' do
      member(inbox_x)
      Whatsapp::Groups::SystemInbox.row_for!(group)
      described_class.new.perform
      system_message(system_thread, at: 10.minutes.ago, source_id: 'WHILE_OFF', sender: author)
      system_message(Conversation.where(contact_id: group.id).last, at: 1.minute.ago, source_id: 'AFTER', sender: author)
      ContactInbox.where(inbox: inbox_x, contact: group).update_all(group_filed_since: 5.minutes.ago) # rubocop:disable Rails/SkipsModelValidations

      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      expect(replica_in(inbox_x).messages.pluck(:source_id)).to eq(%w[AFTER])
    end

    it 'copies into the replica of an inbox the group was turned on in after the move' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      y_row = member(inbox_y)
      y_row.update_columns(group_filed_since: 10.minutes.ago) # rubocop:disable Rails/SkipsModelValidations
      y_live = Conversation.create!(account: account, inbox: inbox_y, contact: group, contact_inbox: y_row, group_type: :group)
      system_message(thread, at: 1.minute.ago, source_id: 'LATE', sender: author)

      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      expect(y_live.messages.pluck(:source_id)).to eq(%w[LATE])
      expect(WhatsappGroupReplicaMigration.find_by(group_contact_id: group.id).replica_conversation_ids).to include(y_live.id)
    end
  end

  # Review round 3 of #1143.
  describe 'the cases review round 3 found' do
    def stamp(message, at)
      message.update_columns(content_attributes: message.content_attributes.merge('external_created_at' => at.to_i)) # rubocop:disable Rails/SkipsModelValidations
      message
    end

    it 'gives an inbox nothing sent before its filing boundary that an older worker filed late' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 2.hours.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      ContactInbox.where(inbox: inbox_x, contact: group).update_all(group_filed_since: 5.minutes.ago) # rubocop:disable Rails/SkipsModelValidations
      stamp(system_message(thread, at: Time.current, source_id: 'SENT_WHILE_OFF', sender: author), 10.minutes.ago)

      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      expect(replica_in(inbox_x).messages.pluck(:source_id)).to eq(%w[S1])
    end

    it 'opens the replica of an inbox the group was turned on in, for the first message an older worker files for it' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      member(inbox_y).update_columns(group_filed_since: 10.minutes.ago) # rubocop:disable Rails/SkipsModelValidations
      system_message(thread, at: 1.minute.ago, source_id: 'FIRST_Y', sender: author)

      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      expect(replica_in(inbox_y).messages.pluck(:source_id)).to eq(%w[FIRST_Y])
      expect(WhatsappGroupReplicaMigration.find_by(group_contact_id: group.id).replica_conversation_ids).to include(replica_in(inbox_y).id)
    end

    it 'gives back what a replica of an inbox turned off before the move again received' do
      x_row = member(inbox_x)
      Whatsapp::Groups::SystemInbox.row_for!(group)
      described_class.new.perform
      live = Conversation.create!(account: account, inbox: inbox_x, contact: group, contact_inbox: x_row, group_type: :group)
      replica_message(live, source_id: 'IN_X', sender: author, message_type: :incoming)
      x_row.update_columns(group_enabled: false) # rubocop:disable Rails/SkipsModelValidations
      member(inbox_y)
      travel 1.minute do
        system_message(system_thread, at: Time.current, source_id: 'OLD1', sender: author)
        Whatsapp::Groups::ReplicaCatchUpJob.perform_now
      end

      roll_back

      system_rows = Message.where(inbox_id: Whatsapp::Groups::SystemInbox.find(account).id)
      expect(system_rows.pluck(:source_id)).to include('IN_X', 'OLD1')
    end

    it 'gives back the edit and the file state of a message both workers filed' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      live = replica_message(replica_in(inbox_x), source_id: 'DUP1', sender: author, message_type: :incoming, content: 'original')
      system_message(thread, at: Time.current, source_id: 'DUP1', sender: author, content: 'original',
                             content_attributes: { 'is_unsupported' => true })
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now
      live.group_message_content.update_columns(content: 'editada') # rubocop:disable Rails/SkipsModelValidations
      live.update_columns(content_attributes: live.content_attributes.merge('is_edited' => true), updated_at: 1.minute.from_now) # rubocop:disable Rails/SkipsModelValidations

      roll_back

      rows = Message.where(conversation_id: thread.id, source_id: 'DUP1')
      expect(rows.count).to eq(1)
      expect(rows.first.content).to eq('editada')
      expect(rows.first.content_attributes['is_unsupported']).to be_nil
    end

    it 'keeps the notes a rollback left in an inbox out of a later restore of the legacy history' do
      member(inbox_x)
      member(inbox_y)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      replica_message(replica_in(inbox_x), private: true, message_type: :outgoing, sender: admin, content: 'só de X')
      roll_back

      Whatsapp::Groups::HistoryMerge.new(group).perform

      expect(Message.find_by!(content: 'só de X').conversation.inbox_id).to eq(inbox_x.id)
    end

    it 'takes a survey answer to the system conversation even when its replica stays for a note' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      replica = replica_in(inbox_x)
      survey = replica_message(replica, message_type: :template, content_type: 'input_csat', sender: nil)
      response = create(:csat_survey_response, account: account, conversation: replica, message: survey, contact: author)
      replica_message(replica, private: true, message_type: :outgoing, sender: admin, content: 'só de X')

      roll_back

      expect(response.reload.conversation_id).to eq(response.message.conversation_id)
      expect(response.conversation_id).to eq(thread.id)
    end

    it 'does not point a survey answer at a message another account owns, by a forged origin' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      foreign = create(:message)
      survey = replica_message(replica_in(inbox_x), message_type: :template, content_type: 'input_csat', sender: nil,
                                                    content_attributes: { Whatsapp::Groups::ReplicaMigration::Copier::MIGRATED_FROM => foreign.id })
      response = create(:csat_survey_response, account: account, conversation: replica_in(inbox_x), message: survey, contact: author)

      roll_back

      expect(response.reload.message_id).not_to eq(foreign.id)
    end
  end

  # Review round 4 of #1143.
  describe 'the cases review round 4 found' do
    it 'keeps the readable text of a message an older worker filed when a newer one filed a placeholder' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      replica_message(replica_in(inbox_x), source_id: 'DUP2', sender: author, message_type: :incoming, content: nil,
                                           content_attributes: { 'is_unsupported' => true })
      readable = system_message(thread, at: Time.current, source_id: 'DUP2', sender: author, content: 'legível')
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      expect(readable.reload.content).to eq('legível')
      expect(readable.content_attributes['is_unsupported']).to be_nil
    end

    it 'keeps the later edit of a message both workers filed when both copies were edited' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      replica_message(replica_in(inbox_x), source_id: 'EDIT2', sender: author, message_type: :incoming, content: 'segunda edição',
                                           content_attributes: { 'is_edited' => true, 'edited_at' => 200 })
      older = system_message(thread, at: Time.current, source_id: 'EDIT2', sender: author, message_type: :incoming, content: 'primeira edição',
                                     content_attributes: { 'is_edited' => true, 'edited_at' => 100 })
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      expect(older.reload.content).to eq('segunda edição')
      expect(older.processed_message_content).to eq('segunda edição')
      expect(older.content_attributes['edited_at']).to eq(200)
    end

    it 'keeps the revoke a newer worker stored on a message both workers filed, with the text the system row holds' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      replica_message(replica_in(inbox_x), source_id: 'REVOKE2', sender: author, message_type: :incoming, content: nil,
                                           content_attributes: { 'is_unsupported' => true, 'deleted_by_contact' => true })
      kept = system_message(thread, at: Time.current, source_id: 'REVOKE2', sender: author, message_type: :incoming, content: 'legível')
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      expect(kept.reload.content_attributes['deleted_by_contact']).to be(true)
      expect(kept.content).to eq('legível')
      expect(kept.content_attributes['is_unsupported']).to be_nil
    end

    it 'keeps every card of a share a newer worker decoded where the older one filed one placeholder' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      files = %w[Ana Bia].map do |name|
        card = build(:message, account: account, inbox: inbox_x, conversation: replica_in(inbox_x), source_id: 'CARDS1', sender: author,
                               message_type: :incoming, content: name)
        file = card.attachments.build(account_id: account.id, file_type: :contact, fallback_title: name)
        card.save!(validate: false)
        file
      end
      system_message(thread, at: Time.current, source_id: 'CARDS1', sender: author, message_type: :incoming, content: nil,
                             content_attributes: { 'is_unsupported' => true })
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      rows = Message.where(conversation_id: thread.id, source_id: 'CARDS1')
      expect(Attachment.where(message_id: rows.select(:id)).pluck(:id)).to match_array(files.map(&:id))
      expect(rows.count).to eq(2)
    end

    it 'keeps the deletion of a message both workers filed over a readable copy another replica changed later' do
      member(inbox_x)
      member(inbox_y)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      replica_message(replica_in(inbox_x), source_id: 'DEL2', sender: author, message_type: :incoming, content: 'apagada',
                                           content_attributes: { 'deleted' => true }, updated_at: 2.minutes.ago)
      replica_message(replica_in(inbox_y), source_id: 'DEL2', sender: author, message_type: :incoming, content: 'legível', status: :read,
                                           updated_at: Time.current)
      system_message(thread, at: Time.current, source_id: 'DEL2', sender: author, message_type: :incoming, content: nil,
                             content_attributes: { 'is_unsupported' => true })
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      rows = Message.where(conversation_id: thread.id, source_id: 'DEL2')
      expect(rows.count).to eq(1)
      expect(rows.first.content_attributes['deleted']).to be(true)
    end

    it 'keeps the download reference a newer worker still holds for a file the older one gave up on' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      reference = { Whatsapp::Session::Inbound::MessageAttributes::HISTORY_MEDIA => true, 'pending_media' => { 'url' => 'ref' },
                    'pending_chat' => { 'id' => 'chat' }, 'is_unsupported' => true }
      replica_message(replica_in(inbox_x), source_id: 'MEDIA2', sender: author, message_type: :incoming, content: nil, content_attributes: reference)
      system_message(thread, at: Time.current, source_id: 'MEDIA2', sender: author, message_type: :incoming, content: nil,
                             content_attributes: { 'is_unsupported' => true, 'media_unavailable' => true })
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      rows = Message.where(conversation_id: thread.id, source_id: 'MEDIA2')
      expect(rows.count).to eq(1)
      expect(rows.first.content_attributes['pending_media']).to eq('url' => 'ref')
    end

    it 'keeps a revoke the older worker recorded when the newer one holds the readable text' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      replica_message(replica_in(inbox_x), source_id: 'REVOKE3', sender: author, message_type: :incoming, content: 'legível')
      system_message(thread, at: Time.current, source_id: 'REVOKE3', sender: author, message_type: :incoming, content: nil,
                             content_attributes: { 'is_unsupported' => true, 'deleted_by_contact' => true })
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      rows = Message.where(conversation_id: thread.id, source_id: 'REVOKE3')
      expect(rows.count).to eq(1)
      expect(rows.first.content).to eq('legível')
      expect(rows.first.content_attributes['deleted_by_contact']).to be(true)
    end

    def card_in(conversation, source_id, name)
      card = build(:message, account: account, inbox: conversation.inbox, conversation: conversation, source_id: source_id, sender: author,
                             message_type: :incoming, content: name)
      file = card.attachments.build(account_id: account.id, file_type: :contact, fallback_title: name)
      card.save!(validate: false)
      file
    end

    def image_in(conversation, **attributes)
      message = build(:message, account: account, inbox: conversation.inbox, conversation: conversation, sender: author,
                                message_type: :incoming, **attributes)
      message.attachments.build(account_id: account.id, file_type: :image,
                                file: Rack::Test::UploadedFile.new(Rails.root.join('spec/assets/avatar.png'), 'image/png'))
      message.save!(validate: false)
      message
    end

    it 'restores a share two replicas decoded over one placeholder as its two cards' do
      member(inbox_x)
      member(inbox_y)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      names = %w[Ana Bia]
      [inbox_x, inbox_y].each { |inbox| names.each { |name| card_in(replica_in(inbox), 'CARDS2', name) } }
      system_message(thread, at: Time.current, source_id: 'CARDS2', sender: author, message_type: :incoming, content: nil,
                             content_attributes: { 'is_unsupported' => true })
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      expect(Message.where(conversation_id: thread.id, source_id: 'CARDS2').pluck(:content)).to match_array(%w[Ana Bia])
    end

    it 'leaves the system history no replica filed again as it was' do
      member(inbox_x)
      thread = system_thread
      old_cards = %w[Ana Bia].map { |name| system_message(thread, at: 2.hours.ago, source_id: 'OLD', sender: author, content: name) }
      old_cards.last.update_columns(content_attributes: { 'deleted' => true }) # rubocop:disable Rails/SkipsModelValidations
      described_class.new.perform
      replica_message(replica_in(inbox_x), source_id: 'DUPX', sender: author, message_type: :incoming, content: 'nova')
      system_message(thread, at: Time.current, source_id: 'DUPX', sender: author, message_type: :incoming, content: 'nova')
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      expect(Message.where(id: old_cards.map(&:id)).count).to eq(2)
    end

    it 'keeps the id of the system row a merged message had, which queued work names' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      image_in(replica_in(inbox_x), source_id: 'MEDIA3', content: 'legenda nova',
                                    content_attributes: { 'is_edited' => true, 'edited_at' => 200 })
      system_row = system_message(thread, at: Time.current, source_id: 'MEDIA3', sender: author, message_type: :incoming, content: 'legenda',
                                          content_attributes: { 'is_unsupported' => true })
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      rows = Message.where(conversation_id: thread.id, source_id: 'MEDIA3')
      expect(rows.pluck(:id)).to eq([system_row.id])
      expect(system_row.reload.content).to eq('legenda nova')
      expect(Attachment.where(message_id: system_row.id).count).to eq(1)
    end

    it 'keeps the quote the system row holds when the replica copy wins with its file' do
      member(inbox_x)
      thread = system_thread
      parent = system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      image_in(replica_in(inbox_x), source_id: 'QUOTE1', content: nil)
      system_message(thread, at: Time.current, source_id: 'QUOTE1', sender: author, message_type: :incoming, content: nil,
                             content_attributes: { 'in_reply_to' => parent.id })
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      row = Message.find_by!(conversation_id: thread.id, source_id: 'QUOTE1')
      expect(row.content_attributes['in_reply_to']).to eq(parent.id)
      expect(Attachment.where(message_id: row.id).count).to eq(1)
    end

    it 'points the quote only a replica copy holds at the parent the rollback copied back' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      replica = replica_in(inbox_x)
      parent = replica_message(replica, source_id: 'PARENT2', sender: author, message_type: :incoming, content: 'pergunta')
      image_in(replica, source_id: 'QUOTE2', content: nil, content_attributes: { 'in_reply_to' => parent.id })
      system_message(thread, at: Time.current, source_id: 'QUOTE2', sender: author, message_type: :incoming, content: nil,
                             content_attributes: { 'is_unsupported' => true })
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      restored_parent = Message.find_by!(conversation_id: thread.id, source_id: 'PARENT2')
      expect(Message.find_by!(conversation_id: thread.id, source_id: 'QUOTE2').content_attributes['in_reply_to']).to eq(restored_parent.id)
    end

    it 'keeps the newer caption edit the system row holds when the replica copy wins with its file' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      image_in(replica_in(inbox_x), source_id: 'MEDIA4', content: 'legenda velha', content_attributes: { 'is_edited' => true, 'edited_at' => 100 })
      system_row = system_message(thread, at: Time.current, source_id: 'MEDIA4', sender: author, message_type: :incoming, content: 'legenda nova',
                                          content_attributes: { 'is_edited' => true, 'edited_at' => 300 })
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      expect(system_row.reload.content).to eq('legenda nova')
      expect(system_row.content_attributes['edited_at']).to eq(300)
      expect(Attachment.where(message_id: system_row.id).count).to eq(1)
    end

    it 'restores a share one account number sent, which two replicas stored as echoes, as its two cards' do
      member(inbox_x)
      member(inbox_y)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      names = %w[Ana Bia]
      [inbox_x, inbox_y].each do |inbox|
        names.each do |name|
          card = build(:message, account: account, inbox: inbox, conversation: replica_in(inbox), source_id: 'ECHO2', sender: nil,
                                 message_type: :incoming, content: name,
                                 content_attributes: { Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR => inbox_x.id })
          card.attachments.build(account_id: account.id, file_type: :contact, fallback_title: name)
          card.save!(validate: false)
        end
      end
      system_message(thread, at: Time.current, source_id: 'ECHO2', sender: nil, message_type: :outgoing, content: nil,
                             sent_via_inbox_id: inbox_x.id, content_attributes: { 'is_unsupported' => true })
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      expect(Message.where(conversation_id: thread.id, source_id: 'ECHO2').pluck(:content)).to match_array(names)
    end

    it 'keeps a message a replica deleted deleted over the edit the system row holds' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      replica_message(replica_in(inbox_x), source_id: 'DEL3', sender: author, message_type: :incoming, content: 'This message was deleted',
                                           content_attributes: { 'deleted' => true })
      system_row = system_message(thread, at: Time.current, source_id: 'DEL3', sender: author, message_type: :incoming, content: 'texto editado',
                                          content_attributes: { 'is_edited' => true, 'edited_at' => 300 })
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      expect(system_row.reload.content_attributes['deleted']).to be(true)
      expect(system_row.content).to eq('This message was deleted')
      expect(system_row.processed_message_content).to eq('This message was deleted')
      expect(system_row.content_attributes['edited_at']).to be_nil
    end

    it 'keeps the inbox that delivered the replica copy a system placeholder takes' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      replica_message(replica_in(inbox_x), source_id: 'DELIV2', sender: author, message_type: :incoming, content: 'legível')
      system_row = system_message(thread, at: Time.current, source_id: 'DELIV2', sender: author, message_type: :incoming, content: nil,
                                          content_attributes: { 'is_unsupported' => true })
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      expect(system_row.reload.content).to eq('legível')
      expect(system_row.content_attributes[Whatsapp::Groups::Admission::DELIVERED_BY]).to eq(inbox_x.id)
    end

    it 'gives each card of a share both workers filed its own file back' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      files = %w[Ana Bia].map do |name|
        card = build(:message, account: account, inbox: inbox_x, conversation: replica_in(inbox_x), source_id: 'CARDS', sender: author,
                               message_type: :incoming, content: name)
        file = card.attachments.build(account_id: account.id, file_type: :contact, fallback_title: name)
        card.save!(validate: false)
        file
      end
      %w[Ana Bia].each { |name| system_message(thread, at: Time.current, source_id: 'CARDS', sender: author, content: name) }
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      roll_back

      cards = Message.where(conversation_id: thread.id, source_id: 'CARDS').order(:id)
      expect(cards.map { |card| [card.content, Attachment.where(message_id: card.id).pluck(:id)] })
        .to eq([['Ana', [files.first.id]], ['Bia', [files.last.id]]])
    end

    it 'opens the replica of an inbox turned on since the move for a reply an older worker scheduled through it' do
      member(inbox_x)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      member(inbox_y)
      schedule = build(:scheduled_message, account: account, inbox: thread.inbox, conversation: thread, author: admin, status: :pending,
                                           scheduled_at: 1.hour.from_now, sent_via_inbox_id: inbox_y.id)
      schedule.save!(validate: false)

      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      expect(schedule.reload.conversation_id).to eq(replica_in(inbox_y)&.id)
    end

    it 'gives a late note to an inbox of its author that was filing when it was written' do
      member(inbox_x)
      member(inbox_y)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      [inbox_x, inbox_y].each { |inbox| create(:inbox_member, user: admin, inbox: inbox) }
      first, second = [inbox_x, inbox_y].sort_by(&:id)
      ContactInbox.where(inbox: first, contact: group).update_all(group_filed_since: 1.minute.ago) # rubocop:disable Rails/SkipsModelValidations
      ContactInbox.where(inbox: second, contact: group).update_all(group_filed_since: 30.minutes.ago) # rubocop:disable Rails/SkipsModelValidations
      note = system_message(thread, at: 10.minutes.ago, private: true, message_type: :outgoing, sender: admin, content: 'nota tardia')

      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      expect(described_class.copies_of(note).map(&:conversation_id)).to eq([replica_in(second).id])
    end

    it 'rolls back two replicas kept for notes that waited on the same rule' do
      member(inbox_x)
      member(inbox_y)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      described_class.new.perform
      rule = create(:automation_rule, account: account)
      [inbox_x, inbox_y].each do |inbox|
        replica = replica_in(inbox)
        create(:automation_rule_pending_execution, account: account, automation_rule: rule, conversation: replica,
                                                   message: replica.messages.find_by!(source_id: 'S1'), episode_key: 'mesmo')
        replica_message(replica, private: true, message_type: :outgoing, sender: admin, content: "nota de #{inbox.id}")
      end

      expect { roll_back }.not_to raise_error
      expect(Message.where(content: ["nota de #{inbox_x.id}", "nota de #{inbox_y.id}"]).count).to eq(2)
    end
  end
end
