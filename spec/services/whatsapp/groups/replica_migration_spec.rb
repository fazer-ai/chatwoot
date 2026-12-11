require 'rails_helper'

# Moving the WhatsApp groups the system inbox holds to one replica per inbox (#1134), and back.
describe Whatsapp::Groups::ReplicaMigration do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:channel_c) { groups_baileys_channel('+5511900000003', 'https://c.baileys.test') }
  let(:channel_d) { groups_baileys_channel('+5511900000004', 'https://d.baileys.test') }
  let(:inbox_c) { channel_c.inbox }
  let(:inbox_d) { channel_d.inbox }
  let(:group) { create(:contact, account: account, identifier: group_jid, group_type: :group, name: 'Equipe') }
  let(:author) { create(:contact, account: account, name: 'Autora', phone_number: '+5511912345678') }

  def member(inbox, enabled: true, left: false, created_at: Time.current)
    ContactInbox.create!(inbox: inbox, contact: group, source_id: group_source_id, group_enabled: enabled,
                         group_left_at: (left ? 1.day.ago : nil), created_at: created_at)
  end

  def system_thread(**attributes)
    row = Whatsapp::Groups::SystemInbox.row_for!(group)
    Conversation.create!(account: account, inbox: row.inbox, contact: group, contact_inbox: row, group_type: :group, **attributes)
  end

  # Written as the system inbox wrote it, past the outgoing validation a person's send goes through.
  def system_message(thread, at:, **attributes)
    message = build(:message, account: account, inbox: thread.inbox, conversation: thread, created_at: at, **attributes)
    message.save!(validate: false)
    message
  end

  def author_user = @author_user ||= create(:user, account: account, role: :administrator)
  def replicas = Conversation.group_replicas.where(contact_id: group.id).order(:inbox_id)
  def replica_in(inbox) = replicas.find_by(inbox_id: inbox.id)

  describe 'where replicas open' do
    it 'opens one in each inbox the group is seen through, and records them' do
      member(inbox_x)
      member(inbox_y)
      member(inbox_c, enabled: false)
      member(inbox_d, left: true)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)

      described_class.new.perform

      expect(replicas.pluck(:inbox_id)).to eq([inbox_x.id, inbox_y.id])
      record = WhatsappGroupReplicaMigration.find_by!(group_contact_id: group.id)
      expect(record.replica_conversation_ids).to match_array(replicas.pluck(:id))
      expect(record.system_conversation_ids).to eq([thread.id])
    end

    it 'gives a group off everywhere one resolved replica in its oldest membership' do
      member(inbox_x, enabled: false, created_at: 1.day.ago)
      member(inbox_y, enabled: false, created_at: 1.week.ago)
      thread = system_thread(status: :open)
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)

      described_class.new.perform

      expect(replicas.map { |replica| [replica.inbox_id, replica.status] }).to eq([[inbox_y.id, 'resolved']])
      expect(replicas.first.messages.where(source_id: 'S1')).to exist
    end

    it 'records a group with no real inbox left and leaves its system conversation as it was' do
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)

      described_class.new.perform

      expect(replicas).to be_empty
      expect(WhatsappGroupReplicaMigration.find_by(group_contact_id: group.id)).to be_present
      expect(thread.reload.messages.pluck(:source_id)).to eq(['S1'])
    end
  end

  describe 'the history' do
    before do
      member(inbox_x)
      member(inbox_y)
    end

    it 'copies every message to every replica as thin rows, in order, with text and file once' do # rubocop:disable RSpec/MultipleExpectations
      thread = system_thread
      first = system_message(thread, at: 2.hours.ago, source_id: 'S1', content: 'primeira', sender: author)
      photo = build(:message, :with_attachment, account: account, inbox: thread.inbox, conversation: thread, created_at: 1.hour.ago,
                                                source_id: 'S2', content: 'foto', sender: author)
      photo.save!(validate: false)

      described_class.new.perform

      [inbox_x, inbox_y].each do |inbox|
        rows = replica_in(inbox).messages.order(:id)
        expect(rows.map(&:source_id)).to eq(%w[S1 S2])
        expect(rows.map(&:created_at)).to eq([first.created_at, photo.created_at])
        expect(rows.map { |row| row.read_attribute(:content) }).to all(be_nil)
        expect(rows.map(&:content)).to eq(%w[primeira foto])
        expect(rows.last.attachments.map(&:id)).to eq(photo.attachments.map(&:id))
      end
      expect(GroupMessageContent.where(group_contact_id: group.id).pluck(:source_id)).to contain_exactly('S1', 'S2')
      expect(Attachment.count).to eq(1)
      expect(photo.reload.group_message_content.attachments_message_id).to eq(photo.id)
    end

    it 'files what a number of the account sent as outgoing in its replica and as its echo in the others' do
      thread = system_thread
      sent = system_message(thread, at: 1.hour.ago, source_id: 'S1', message_type: :outgoing, sent_via_inbox_id: inbox_x.id)

      described_class.new.perform

      own = replica_in(inbox_x).messages.find_by!(source_id: 'S1')
      echo = replica_in(inbox_y).messages.find_by!(source_id: 'S1')
      expect(own).to be_outgoing
      expect(echo).to be_incoming
      expect(echo.sender.phone_number).to eq(channel_x.phone_number)
      expect(echo.content_attributes[Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR]).to eq(inbox_x.id)
      expect(echo.content).to eq(sent.content)
    end

    it 'points a quoted reply and a reaction at the message of their own replica' do
      thread = system_thread
      original = system_message(thread, at: 3.hours.ago, source_id: 'S1', sender: author)
      system_message(thread, at: 2.hours.ago, source_id: 'S2', sender: author, content_attributes: { in_reply_to: original.id })
      system_message(thread, at: 1.hour.ago, source_id: 'S3', sender: author, content: '👍',
                             content_attributes: { is_reaction: true, in_reply_to: original.id })

      described_class.new.perform

      [inbox_x, inbox_y].each do |inbox|
        rows = replica_in(inbox).messages.index_by(&:source_id)
        expect(rows['S2'].content_attributes['in_reply_to']).to eq(rows['S1'].id)
        expect(rows['S3'].content_attributes['in_reply_to']).to eq(rows['S1'].id)
        expect(rows['S3'].read_attribute(:content)).to eq('👍')
      end
    end

    it 'keeps a private note once, in a replica its author can see' do
      agent = create(:user, account: account, role: :agent)
      create(:inbox_member, inbox: inbox_y, user: agent)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, private: true, message_type: :outgoing, sender: agent, content: 'nota interna')

      described_class.new.perform

      notes = Message.where(conversation_id: replicas.select(:id), private: true)
      expect(notes.map { |note| [note.inbox_id, note.content] }).to eq([[inbox_y.id, 'nota interna']])
    end

    it 'carries the handling, the assignee only where they can still be assigned' do
      agent = create(:user, account: account, role: :agent)
      create(:inbox_member, inbox: inbox_x, user: agent)
      team = create(:team, account: account)
      seen = 30.minutes.ago
      thread = system_thread(priority: :high, team: team, agent_last_seen_at: seen)
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      thread.update!(status: :snoozed, snoozed_until: 1.day.from_now, label_list: %w[vip suporte])
      thread.update_columns(assignee_id: agent.id) # rubocop:disable Rails/SkipsModelValidations

      described_class.new.perform

      x = replica_in(inbox_x)
      y = replica_in(inbox_y)
      [x, y].each do |replica|
        expect([replica.status, replica.priority, replica.team_id]).to eq(['snoozed', 'high', team.id])
        expect(replica.snoozed_until.to_i).to eq(thread.snoozed_until.to_i)
        expect(replica.agent_last_seen_at.to_i).to eq(seen.to_i)
        expect(replica.label_list).to match_array(%w[vip suporte])
      end
      expect([x.assignee_id, y.assignee_id]).to eq([agent.id, nil])
    end

    it 'announces nothing: no webhook, automation, bot or notification sees a new conversation' do
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      allow(Rails.configuration.dispatcher).to receive(:dispatch)

      described_class.new.perform

      expect(replicas.count).to eq(2)
      expect(Rails.configuration.dispatcher).not_to have_received(:dispatch)
    end
  end

  describe 'automation rules naming a system inbox' do
    it 'names the inboxes that show groups instead, or drops the condition when there are none' do
      member(inbox_x)
      member(inbox_y)
      system_thread
      inbox_c
      system_id = Whatsapp::Groups::SystemInbox.find(account).id
      priority = { 'attribute_key' => 'priority', 'filter_operator' => 'equal_to', 'values' => ['high'], 'query_operator' => nil }
      named = create(:automation_rule, account: account, conditions: [
                       { 'attribute_key' => 'inbox_id', 'filter_operator' => 'equal_to', 'values' => [system_id], 'query_operator' => 'and' },
                       priority
                     ])
      other_account = create(:account)
      other_system = Whatsapp::Groups::SystemInbox.for!(other_account)
      lonely = create(:automation_rule, account: other_account, conditions: [
                        { 'attribute_key' => 'inbox_id', 'filter_operator' => 'equal_to', 'values' => [other_system.id], 'query_operator' => 'and' },
                        priority
                      ])

      described_class.new.perform

      expect(named.reload.conditions.first['values']).to eq([inbox_x.id, inbox_y.id])
      expect(named.conditions.last).to eq(priority)
      expect(lonely.reload.conditions).to eq([priority])
      expect(lonely).to be_active
    end
  end

  describe 'a group that fails' do
    let(:other_jid) { %w[120363000000000099 g.us].join('@') }
    let(:other) { create(:contact, account: account, identifier: other_jid, group_type: :group, name: 'Outro') }

    it 'is rolled back alone, keeps its system conversation, and moves on the next run' do # rubocop:disable RSpec/MultipleExpectations
      member(inbox_x)
      ContactInbox.create!(inbox: inbox_x, contact: other, source_id: '120363000000000099', group_enabled: true)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      other_row = Whatsapp::Groups::SystemInbox.row_for!(other)
      other_thread = Conversation.create!(account: account, inbox: other_row.inbox, contact: other, contact_inbox: other_row, group_type: :group)
      system_message(other_thread, at: 1.hour.ago, source_id: 'O1', sender: author)
      calls = 0
      allow_any_instance_of(Whatsapp::Groups::ReplicaMigration::Copier).to receive(:catch_up).and_wrap_original do |original, *args, **kwargs| # rubocop:disable RSpec/AnyInstance
        calls += 1
        raise ActiveRecord::StatementInvalid, 'injected' if original.receiver.send(:group_contact).id == group.id && calls < 3

        original.call(*args, **kwargs)
      end

      expect { described_class.new.perform }.to raise_error(described_class::Incomplete)
      expect(replicas).to be_empty
      expect(WhatsappGroupReplicaMigration.where(group_contact_id: group.id)).to be_empty
      expect(Conversation.group_replicas.where(contact_id: other.id).count).to eq(1)
      expect(Whatsapp::Groups::Replicas.group?(Contact.find(group.id))).to be(false)

      described_class.new.perform

      expect(replicas.count).to eq(1)
      expect(Conversation.group_replicas.where(contact_id: other.id).count).to eq(1)
      expect(Message.where(source_id: 'O1').count).to eq(2)
    end
  end

  describe 'after the move' do
    let!(:thread) do
      member(inbox_x)
      member(inbox_y)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author, content: 'antes')
      thread
    end

    before { described_class.new.perform }

    it 'files a live delivery in the replicas only' do
      before_rows = thread.messages.reload.pluck(:id, :content)

      deliver(inbox_x, group_message('LIVE1', text: 'depois'))
      deliver(inbox_y, group_message('LIVE1', text: 'depois'))

      expect(Message.where(source_id: 'LIVE1').pluck(:conversation_id)).to contain_exactly(replica_in(inbox_x).id, replica_in(inbox_y).id)
      expect(thread.messages.reload.pluck(:id, :content)).to eq(before_rows)
    end

    it 'hides the system conversation from everyone and closes it to replies' do
      admin = create(:user, account: account, role: :administrator)
      visible = Conversations::PermissionFilterService.new(account.conversations, admin, account).perform

      expect(visible.pluck(:id)).to match_array(replicas.pluck(:id))
      agent = create(:user, account: account, role: :agent)
      create(:inbox_member, user: agent, inbox: inbox_x)
      [false, true].each do |hint|
        seen = Conversations::PermissionFilterService.new(account.conversations, agent, account, plan_hint_selective_filter: hint).perform
        expect(seen.pluck(:id)).to eq([replica_in(inbox_x).id])
      end
      expect(Whatsapp::Groups::SendAs.reply_open(thread)).to be(false)
      reply = Message.new(account: account, inbox: thread.inbox, conversation: thread, message_type: :outgoing, sender: admin, content: 'oi')
      expect(reply).not_to be_valid
      expect(reply.errors[:base]).to eq([I18n.t('errors.whatsapp.group_thread_moved')])
    end

    it 'copies what an older worker filed in the system conversation afterwards' do
      system_message(thread, at: Time.current, source_id: 'LATE1', sender: author, content: 'tarde')

      Whatsapp::Groups::ReplicaCatchUpJob.perform_now
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      expect(Message.where(source_id: 'LATE1').where.not(conversation_id: thread.id).pluck(:inbox_id)).to contain_exactly(inbox_x.id, inbox_y.id)
    end

    it 'rolls back to the system conversation, keeping what the replicas received meanwhile' do # rubocop:disable RSpec/MultipleExpectations
      deliver(inbox_x, group_message('LIVE1', text: 'depois'))
      deliver(inbox_y, group_message('LIVE1', text: 'depois'))
      deliver(inbox_x, group_message('MINE1', text: 'eu mesmo', from_me: true))
      deliver(inbox_y, group_message('MINE1', text: 'eu mesmo', author: ['11111111@lid', '5511900000001@s.whatsapp.net']))
      agent = create(:user, account: account, role: :administrator)
      create(:message, account: account, inbox: inbox_x, conversation: replica_in(inbox_x), private: true, message_type: :outgoing,
                       sender: agent, content: 'nota depois')

      Whatsapp::Groups::ReplicaMigration::Rollback.new.perform

      rows = thread.messages.reload
      expect(rows.where(source_id: 'LIVE1').pluck(:content)).to eq(['depois'])
      mine = rows.find_by!(source_id: 'MINE1')
      expect([mine.message_type, mine.sent_via_inbox_id]).to eq(['outgoing', inbox_x.id])
      expect(rows.where(private: true).pluck(:content)).to eq(['nota depois'])
      expect(rows.where.not(group_message_content_id: nil)).to be_empty
      expect(rows.find_by!(source_id: 'S1').content).to eq('antes')
      expect(replicas).to be_empty
      expect(WhatsappGroupReplicaMigration.count).to eq(0)
      expect(Whatsapp::Groups::Replicas.group?(Contact.find(group.id))).to be(false)
    end

    it 'rolls back an edit and a deletion made through a replica on a message the system conversation holds' do
      replica_in(inbox_x).messages.find_by!(source_id: 'S1').update!(content: 'editada', is_edited: true)
      replica_in(inbox_y).messages.find_by!(source_id: 'S1').update!(deleted_by_contact: true)

      Whatsapp::Groups::ReplicaMigration::Rollback.new.perform

      kept = thread.messages.reload.find_by!(source_id: 'S1')
      expect(kept.content).to eq('editada')
      expect(kept.content_attributes['is_edited']).to be(true)
      expect(kept.content_attributes['deleted_by_contact']).to be(true)
    end

    it 'rolls back every card of a contact share received after the move' do
      cards = %w[um dois]
      [inbox_x, inbox_y].each do |inbox|
        cards.each do |name|
          message = build(:message, account: account, inbox: inbox, conversation: replica_in(inbox), message_type: :incoming,
                                    sender: author, source_id: 'CARD1', content: "cartão #{name}")
          message.attachments.new(account_id: account.id, file_type: :contact, fallback_title: "+55119000000#{name.size}")
          message.save!(validate: false)
        end
      end

      Whatsapp::Groups::ReplicaMigration::Rollback.new.perform

      expect(thread.messages.reload.where(source_id: 'CARD1').order(:id).pluck(:content)).to eq(['cartão um', 'cartão dois'])
    end

    it 'moves a scheduled reply created in a replica back with the number it sends through' do
      scheduled = build(:scheduled_message, account: account, inbox: inbox_y, conversation: replica_in(inbox_y), author: author_user)
      scheduled.save!(validate: false)

      Whatsapp::Groups::ReplicaMigration::Rollback.new.perform

      expect(scheduled.reload.attributes.values_at('conversation_id', 'inbox_id',
                                                   'sent_via_inbox_id')).to eq([thread.id, thread.inbox_id, inbox_y.id])
    end
  end

  describe 'rolling back what changed on migrated rows' do
    let!(:thread) do
      member(inbox_x)
      member(inbox_y)
      thread = system_thread
      system_message(thread, at: 2.hours.ago, private: true, message_type: :outgoing, sender: author_user, content: 'nota antiga')
      %w[um dois].each do |name|
        card = build(:message, account: account, inbox: thread.inbox, conversation: thread, message_type: :incoming, sender: author,
                               source_id: 'CARDS', content: "cartão #{name}", created_at: 1.hour.ago)
        card.attachments.new(account_id: account.id, file_type: :contact, fallback_title: name)
        card.save!(validate: false)
      end
      thread
    end

    before { described_class.new.perform }

    it 'keeps an edit of a migrated private note and a deletion of one card, on their own rows' do
      replica_in(inbox_x).messages.find_by!(private: true).update!(content: 'nota nova')
      replica_in(inbox_y).messages.where(source_id: 'CARDS').order(:id).last.update!(deleted_by_contact: true)

      Whatsapp::Groups::ReplicaMigration::Rollback.new.perform

      expect(thread.messages.reload.where(private: true).pluck(:content)).to eq(['nota nova'])
      cards = thread.messages.where(source_id: 'CARDS').order(:id)
      expect(cards.map { |card| card.content_attributes['deleted_by_contact'] }).to eq([nil, true])
    end

    it 'points a reply sent from a replica schedule at the system row of the same message' do
      sent = build(:message, account: account, inbox: inbox_x, conversation: replica_in(inbox_x), message_type: :outgoing,
                             sender: author_user, source_id: 'SCHED1', content: 'agendada')
      sent.save!(validate: false)
      schedule = build(:scheduled_message, account: account, inbox: inbox_x, conversation: replica_in(inbox_x), author: author_user,
                                           status: :sent, message: sent)
      schedule.save!(validate: false)

      Whatsapp::Groups::ReplicaMigration::Rollback.new.perform

      expect(schedule.reload.message_id).to eq(thread.messages.find_by!(source_id: 'SCHED1').id)
    end
  end

  describe 'scheduled replies' do
    it 'go with the group to the replica of the number they send through' do
      member(inbox_x)
      member(inbox_y)
      thread = system_thread
      system_message(thread, at: 1.hour.ago, source_id: 'S1', sender: author)
      pending = build(:scheduled_message, account: account, inbox: thread.inbox, conversation: thread, author: author_user,
                                          sent_via_inbox_id: inbox_y.id)
      pending.save!(validate: false)
      series = build(:recurring_scheduled_message, account: account, inbox: thread.inbox, conversation: thread, author: author_user,
                                                   sent_via_inbox_id: inbox_x.id, status: :active)
      series.save!(validate: false)

      described_class.new.perform

      expect(pending.reload.attributes.values_at('conversation_id', 'inbox_id')).to eq([replica_in(inbox_y).id, inbox_y.id])
      expect(series.reload.attributes.values_at('conversation_id', 'inbox_id')).to eq([replica_in(inbox_x).id, inbox_x.id])
    end
  end

  describe 'a group that moved with no conversation' do
    it 'moves again once an older worker opens one in the system inbox' do
      member(inbox_x)
      Whatsapp::Groups::SystemInbox.row_for!(group)
      described_class.new.perform
      expect(replicas).to be_empty

      late = system_thread
      system_message(late, at: Time.current, source_id: 'FIRST1', sender: author, content: 'primeira')
      Whatsapp::Groups::ReplicaCatchUpJob.perform_now

      expect(replica_in(inbox_x).messages.pluck(:source_id)).to eq(['FIRST1'])
      expect(WhatsappGroupReplicaMigration.find_by!(group_contact_id: group.id).system_conversation_ids).to eq([late.id])
    end
  end
end
