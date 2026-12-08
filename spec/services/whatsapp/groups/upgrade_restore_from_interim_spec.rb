require 'rails_helper'

# An installation that went from the owner-less model to v3 (.178), back to one conversation per
# inbox (.177.1, which ignores the system inbox and shows it as an ordinary API inbox) and then to
# this version (#1097). Each group's history is in three places, and the system inbox may have been
# renamed, configured, given members or a bot, and written in, none of which reached WhatsApp.
RSpec.describe Whatsapp::Groups::UpgradeRestore do
  include_context 'with a group in two inboxes'

  let(:agent) { create(:user, account: account, role: :agent) }
  let(:participant) { create(:contact, account: account, name: 'Participante', phone_number: '+5511988887777') }

  before { create(:inbox_member, user: agent, inbox: first_inbox) }

  def restore = described_class.new.perform
  def system_inbox = Whatsapp::Groups::SystemInbox.find(account)
  def group_threads = Conversation.where(contact_id: group_contact.id).group_type_group

  def message_in(conversation, **attrs)
    create(:message, account: account, inbox: conversation.inbox, conversation: conversation, **attrs)
  end

  # Written by .177.1, which has none of the checks this version makes on a group's conversation.
  def written_by_interim(factory, **attrs)
    build(factory, account: account, **attrs).tap { |record| record.save!(validate: false) }
  end

  # The group as .178 left it: on in both inboxes, with its conversation in the system inbox.
  def turned_on_in_v3
    [first_row, second_row].each { |row| Whatsapp::Groups::Enable.new(contact_inbox: row.reload).perform }
  end

  context 'when a received file had not come yet in a real inbox' do
    let!(:thread) { thread_in(second_row) }
    let!(:waiting) { message_in(thread, source_id: 'WA-F', sender: participant, content: nil, created_at: 1.hour.ago) }

    before do
      # A message that names no inbox falls back to the group's first row, the first inbox's.
      turned_on_in_v3
    end

    # Bug: the moved message named no inbox, so its download went through another member's
    # session, which never issued that reference.
    it 'fetches it through the session of the inbox that received it' do
      restore

      expect(waiting.reload.inbox).to eq(system_inbox)
      expect(Whatsapp::Groups::Admission.media_channel(waiting)).to eq(second_inbox.channel)
    end

    # Bug: a history file left pending in a real inbox dropped out of every inbox's drain once moved.
    it 'keeps a pending history file in the drain of the inbox that imported it' do
      waiting.update!(content_attributes: { 'history_media' => true })

      restore

      expect(Message.history_media_of(second_inbox).history_media_pending).to include(waiting)
      expect(Message.history_media_of(first_inbox).history_media_pending).not_to include(waiting)
    end
  end

  context 'when the group has two conversations in the system inbox' do
    before { turned_on_in_v3 }

    let!(:resolved) { system_thread(status: :resolved, last_activity_at: 2.days.ago) }
    let!(:open) { system_thread(last_activity_at: 1.day.ago) }

    # Bug: only real inboxes were read, so the second conversation stayed and split the history.
    it 'leaves one, with the messages of both' do
      first = message_in(resolved, source_id: 'WA-S1', sender: participant, content: 'primeira')
      second = message_in(open, source_id: 'WA-S2', sender: participant, content: 'segunda')

      restore

      expect(group_threads.sole.messages.pluck(:id)).to contain_exactly(first.id, second.id)
    end

    # Bug: a conversation opened by hand in the system inbox on .177.1 is not typed as a group's, and
    # became the group's conversation as it was: seen by administrators only, through no inbox.
    it 'keeps the one left typed as the group conversation, seen through the inboxes it is on in' do
      by_hand = written_by_interim(:conversation, inbox: system_inbox, contact: group_contact, contact_inbox: system_row, group_type: :individual)

      restore

      expect(group_threads.sole).to eq(by_hand)
      expect(Conversations::PermissionFilterService.new(account.conversations, agent, account).perform).to include(by_hand)
    end

    # Bug: an extra system conversation was moved as if a real inbox had held it, naming the system
    # inbox as the number its scheduled and outgoing messages leave through.
    it 'names no number for what was scheduled in it' do
      scheduled = written_by_interim(:scheduled_message, inbox: system_inbox, conversation: resolved, author: agent)

      restore

      expect(scheduled.reload.sent_via_inbox_id).to be_nil
      expect(scheduled.conversation).to eq(group_threads.sole)
    end
  end

  context 'when an agent wrote in the system inbox while it was an ordinary inbox' do
    before { turned_on_in_v3 }

    let!(:thread) { system_thread }
    let!(:unsent) do
      written_by_interim(:message, inbox: system_inbox, conversation: thread, message_type: :outgoing, sender: agent,
                                   content: 'respondi pela caixa de arquivo')
    end
    let!(:sent) do
      written_by_interim(:message, inbox: system_inbox, conversation: thread, message_type: :outgoing, sender: agent, content: 'saiu',
                                   source_id: 'WA-OUT', sent_via_inbox_id: first_inbox.id)
    end
    let!(:note) do
      written_by_interim(:message, inbox: system_inbox, conversation: thread, message_type: :outgoing, private: true, sender: agent, content: 'nota')
    end

    # Bug: the reply that never reached WhatsApp kept showing as sent.
    it 'marks what it sent as failed, with the reason, and leaves the rest' do
      restore

      expect(unsent.reload).to be_failed
      expect(unsent.content).to eq('respondi pela caixa de arquivo')
      expect(unsent.external_error).to eq(I18n.t('errors.whatsapp.written_in_groups_archive'))
      expect(sent.reload).to be_sent
      expect(note.reload).to be_sent
    end

    # Bug: the satisfaction survey the inbox sent on resolving, while it had one, also showed as sent.
    it 'marks a survey it sent as failed too' do
      survey = written_by_interim(:message, inbox: system_inbox, conversation: thread, message_type: :template, content_type: :input_csat,
                                            content: 'Avalie o atendimento')

      restore

      expect(survey.reload).to be_failed
    end

    # Bug: a second run would stamp the reason again, or a send job would go out for it.
    it 'changes nothing on a second run' do
      restore
      before = unsent.reload.attributes

      expect { restore }.not_to have_enqueued_job(SendReplyJob)
      expect(unsent.reload.attributes).to eq(before)
    end

    # Bug: the same reply, written in a second conversation of the group in the system inbox, took
    # the system inbox as its number when moved and was no longer recognized as never sent.
    it 'marks it in a second conversation of the group too' do
      extra = system_thread(last_activity_at: 1.week.ago)
      other = written_by_interim(:message, inbox: system_inbox, conversation: extra, message_type: :outgoing, sender: agent, content: 'outra')

      restore

      expect(other.reload).to be_failed
      expect(other.sent_via_inbox_id).to be_nil
    end
  end

  context 'when the system inbox was configured as an ordinary inbox' do
    let(:stranger) { create(:user, account: account, role: :agent) }
    let(:bot) { create(:agent_bot, account: account) }

    before do
      turned_on_in_v3
      system_inbox.update_columns(name: 'Arquivo', enable_auto_assignment: true, greeting_enabled: true, csat_survey_enabled: true, # rubocop:disable Rails/SkipsModelValidations
                                  working_hours_enabled: true, enable_email_collect: true, lock_to_single_conversation: false)
      create(:working_hour, inbox: system_inbox)
      create(:inbox_member, user: stranger, inbox: system_inbox)
      create(:agent_bot_inbox, inbox: system_inbox, agent_bot: bot)
    end

    # Bug: it stayed named and set up as the administrator left it, with its members still seeing
    # every group of the account through it and its bot still served every group message.
    it 'puts it back as this version creates it' do
      restore

      inbox = system_inbox.reload
      expect(inbox.name).to eq(Whatsapp::Groups::SystemInbox::NAME)
      expect(inbox.slice(*Whatsapp::Groups::SystemInbox::SETTINGS.keys.map(&:to_s)).symbolize_keys).to eq(Whatsapp::Groups::SystemInbox::SETTINGS)
      expect(inbox.working_hours).to be_empty
      expect(inbox.inbox_members).to be_empty
      expect(AgentBotInbox.where(inbox: inbox)).to be_empty
      expect(Conversations::PermissionFilterService.new(account.conversations, stranger, account).perform).to be_empty
    end

    # Bug: whoever was assigned through the system inbox stayed the assignee of a conversation they
    # could no longer open.
    it 'unassigns whoever can no longer see the group' do
      thread = system_thread
      thread.update_columns(assignee_id: stranger.id) # rubocop:disable Rails/SkipsModelValidations

      restore

      expect(thread.reload.assignee).to be_nil
    end

    it 'keeps an assignee who still sees the group through a real inbox' do
      thread = system_thread
      thread.update_columns(assignee_id: agent.id) # rubocop:disable Rails/SkipsModelValidations

      restore

      expect(thread.reload.assignee).to eq(agent)
    end

    # Bug: a bot assigned while it ran there kept the group's conversation waiting on it.
    it 'takes the bot off the group conversation' do
      thread = system_thread
      thread.update_columns(assignee_agent_bot_id: bot.id, status: Conversation.statuses[:pending]) # rubocop:disable Rails/SkipsModelValidations

      restore

      expect(thread.reload.assignee_agent_bot_id).to be_nil
      expect(thread).to be_open
    end
  end
end
