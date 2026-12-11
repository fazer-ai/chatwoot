require 'rails_helper'

# An installation that went from the owner-less model to v3 (.178), back to one conversation per
# inbox (.177.1, which ignores the system inbox and shows it as an ordinary API inbox) and then to
# this version (#1097). Each group's history is in three places, and the system inbox may have been
# renamed, configured, given members or a bot, and written in, none of which reached WhatsApp.
RSpec.describe Whatsapp::Groups::UpgradeRestore do
  include_context 'with a group in two inboxes'
  include_context 'with groups filed as the system inbox release did'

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

  # Bug: the conversations were read in the order they were opened, so the one promoted to be the
  # group's was the last opened, not the last one worked.
  it 'makes the most recently worked conversation the group one when there is none yet' do
    worked = thread_in(second_row, last_activity_at: 1.hour.ago)
    thread_in(first_row, last_activity_at: 2.days.ago)

    restore

    expect(group_threads.sole).to eq(worked)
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

    # Bug: a note written in the older one stayed there, in a conversation that was then deleted.
    it 'brings its notes along' do
      note = message_in(resolved, message_type: :outgoing, private: true, content: 'nota do arquivo')

      restore

      expect(note.reload.conversation).to eq(group_threads.sole)
    end

    # Bug: what was moved out of the system inbox counted as an inbox the group's conversation was
    # seen through before, as if its agents had just lost it.
    it 'reports no real inbox when only system conversations were merged' do
      expect(Whatsapp::Groups::HistoryMerge.new(group_contact).perform).to eq([])
    end

    # Bug: a conversation opened by hand in the system inbox on .177.1 is not typed as a group's, and
    # became the group's conversation as it was: seen by administrators only, through no inbox.
    it 'keeps the one left typed as the group conversation, seen by nobody (#1138)' do
      by_hand = written_by_interim(:conversation, inbox: system_inbox, contact: group_contact, contact_inbox: system_row, group_type: :individual)

      restore

      expect(group_threads.sole).to eq(by_hand)
      expect(Conversations::PermissionFilterService.new(account.conversations, agent, account).perform).not_to include(by_hand)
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

  # Bug: a group whose only conversations in the system inbox were opened there by hand was not found.
  it 'merges a group whose system conversations were all opened by hand' do
    turned_on_in_v3
    group_threads.destroy_all
    2.times { written_by_interim(:conversation, inbox: system_inbox, contact: group_contact, contact_inbox: system_row, group_type: :individual) }

    restore

    expect(Conversation.where(contact_id: group_contact.id, inbox_id: system_inbox.id).count).to eq(1)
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

    # Bug: one that had already failed on .178 lost the reason it failed for.
    it 'leaves one that had already failed with its own reason' do
      failed = written_by_interim(:message, inbox: system_inbox, conversation: thread, message_type: :outgoing, sender: agent, content: 'antes',
                                            status: :failed, content_attributes: { 'external_error' => 'motivo anterior' })

      restore

      expect(failed.reload.external_error).to eq('motivo anterior')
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
      expect(unsent.reload.sent_via_inbox_id).to be_nil
      expect(unsent.conversation).to eq(group_threads.sole)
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
      system_inbox.channel.update_columns(webhook_url: 'https://example.com/arquivo') # rubocop:disable Rails/SkipsModelValidations
      create(:inbox_assignment_policy, inbox: system_inbox, assignment_policy: create(:assignment_policy, account: account))
    end

    # Bug: it stayed named and set up as the administrator left it, with its members still seeing
    # every group of the account through it and its bot still served every group message.
    it 'puts it back as this version creates it' do
      restore

      inbox = system_inbox.reload
      expect(inbox.read_attribute(:name)).to eq(Whatsapp::Groups::SystemInbox::NAME)
      expect(inbox.slice(*Whatsapp::Groups::SystemInbox::SETTINGS.keys.map(&:to_s)).symbolize_keys).to eq(Whatsapp::Groups::SystemInbox::SETTINGS)
      expect(inbox.working_hours).to be_empty
      expect(inbox.inbox_members).to be_empty
      expect(AgentBotInbox.where(inbox: inbox)).to be_empty
      expect(Conversations::PermissionFilterService.new(account.conversations, stranger, account).perform).to be_empty
    end

    # Bug: a bot that only observed it went on being sent every group message of the account, and so
    # did a webhook or a Dialogflow integration scoped to it, which also kept conversations waiting.
    it 'drops the bots observing it and the webhooks and integrations scoped to it' do
      create(:agent_bot_observer, inbox: system_inbox, agent_bot: bot)
      create(:webhook, account: account, inbox: system_inbox, url: 'https://example.com/scoped')
      account_wide = create(:webhook, account: account, inbox: nil, url: 'https://example.com/account')
      build(:integrations_hook, :dialogflow, account: account, inbox: system_inbox, hook_type: 'inbox').save!(validate: false)
      waiting = system_thread(status: :pending)

      restore

      expect(AgentBotObserver.where(inbox: system_inbox)).to be_empty
      expect(Webhook.where(account: account)).to contain_exactly(account_wide)
      expect(Integrations::Hook.where(inbox_id: system_inbox.id)).to be_empty
      expect(waiting.reload).to be_open
    end

    # Bug: a rule saved for it on .177.1 went on matching every group of the account, and its webhook
    # action sent each group's messages.
    it 'turns off the rules saved for it alone and stops naming it in the others' do
      inbox_rule = lambda do |*ids|
        create(:automation_rule, account: account, event_name: 'message_created',
                                 conditions: [{ 'attribute_key' => 'inbox_id', 'filter_operator' => 'equal_to', 'values' => ids,
                                                'query_operator' => nil }],
                                 actions: [{ 'action_name' => 'send_webhook_event', 'action_params' => ['https://example.com/rule'] }])
      end
      alone = inbox_rule.call(system_inbox.id)
      shared = inbox_rule.call(system_inbox.id, first_inbox.id)
      elsewhere = inbox_rule.call(first_inbox.id)

      restore

      expect(alone.reload).not_to be_active
      expect(shared.reload).to be_active
      expect(shared.conditions.sole['values']).to eq([first_inbox.id])
      expect(elsewhere.reload.attributes).to eq(elsewhere.attributes)
      expect(elsewhere).to be_active
    end

    # Bug: a rule that named it in one OR branch was turned off whole, and its other branches (another
    # inbox, a label) stopped running too. Decided by Gabriel on 10/12/2026: only that part stops.
    context 'with a rule that named it in one branch' do
      let(:archive) { system_inbox }
      let(:sales_thread) { create(:conversation, account: account, inbox: first_inbox) }
      let(:group_thread) { system_thread }

      def condition(key, values, operator = nil, **extra)
        { 'attribute_key' => key, 'filter_operator' => 'equal_to', 'values' => values, 'query_operator' => operator }
          .merge(extra.transform_keys(&:to_s))
      end

      def rule_with(*conditions)
        create(:automation_rule, account: account, event_name: 'conversation_updated', conditions: conditions,
                                 actions: [{ 'action_name' => 'send_webhook_event', 'action_params' => ['https://example.com/rule'] }])
      end

      def matches?(rule, conversation, changed = {})
        AutomationRules::ConditionsFilterService.new(rule.reload, conversation, { changed_attributes: changed }).perform
      end

      # The other inbox is one the group is not in: a group answers the Inbox condition by the real
      # inboxes it is on (#1087), so only the archive branch could have matched it.
      it 'keeps running for the other inbox, and no longer for the group' do
        other_inbox = create(:inbox, account: account)
        either = rule_with(condition('inbox_id', [archive.id], 'OR'), condition('inbox_id', [other_inbox.id]))
        group_thread

        restore

        expect(either.reload).to be_active
        expect(either).to be_valid
        expect(matches?(either, create(:conversation, account: account, inbox: other_inbox))).to be(true)
        expect(matches?(either, group_thread)).to be(false)
      end

      it 'keeps the order and the operators, a condition on a change included' do
        resolved = { 'status' => %w[open resolved] }
        changed = rule_with(condition('status', { 'from' => ['open'], 'to' => ['resolved'] }, 'AND').merge('filter_operator' => 'attribute_changed'),
                            condition('inbox_id', [archive.id, first_inbox.id]))
        before = changed.conditions
        third_thread = create(:conversation, account: account, inbox: second_inbox)

        restore

        expect(changed.reload.conditions).to eq([before.first, before.last.merge('values' => [first_inbox.id])])
        expect(changed).to be_valid
        expect(matches?(changed, sales_thread, resolved)).to be(true)
        expect(matches?(changed, third_thread, resolved)).to be(false)
      end

      it 'leaves alone a contact attribute called inbox_id' do
        attribute = rule_with(condition('inbox_id', [archive.id], nil, custom_attribute_type: 'contact_attribute'))
        before = attribute.attributes

        restore

        expect(attribute.reload.attributes).to eq(before)
      end
    end

    # Bug: on Enterprise its Captain assistant went on being sent resolved group transcripts.
    it 'drops its Captain assistant', if: defined?(CaptainInbox) do
      build(:captain_inbox, inbox: system_inbox, captain_assistant: create(:captain_assistant, account: account)).save!(validate: false)

      restore

      expect(CaptainInbox.where(inbox: system_inbox)).to be_empty
    end

    # Bug: a Client API session opened there on .177.1 kept its verification. Its token stays, as the
    # socket refuses it (RoomChannel), so running the restore again changes nothing.
    it 'revokes its contact sessions once' do
      row = system_row
      row.update_columns(hmac_verified: true) # rubocop:disable Rails/SkipsModelValidations

      restore
      after_first = row.reload.attributes
      restore

      expect(row.reload.hmac_verified).to be(false)
      expect(row.attributes).to eq(after_first)
    end

    # Bug: its webhook went on receiving every group message of the account, and its assignment
    # policy went on assigning them.
    it 'drops its webhook and its assignment policy' do
      restore

      expect(system_inbox.channel.reload.webhook_url).to be_blank
      expect(InboxAssignmentPolicy.where(inbox: system_inbox)).to be_empty
    end

    # Bug: whoever was assigned through the system inbox stayed the assignee of a conversation they
    # could no longer open.
    it 'unassigns whoever can no longer see the group' do
      thread = system_thread
      thread.update_columns(assignee_id: stranger.id) # rubocop:disable Rails/SkipsModelValidations

      restore

      expect(thread.reload.assignee).to be_nil
    end

    # Bug: with groups off nobody but an administrator sees a group's conversation, so every assignee
    # was released, and turning groups back on found none of them.
    it 'keeps the assignee while groups are off' do
      thread = system_thread
      thread.update_columns(assignee_id: stranger.id) # rubocop:disable Rails/SkipsModelValidations
      allow(Whatsapp::Session::Registry).to receive(:groups_enabled?).and_return(false)

      restore

      expect(thread.reload.assignee).to eq(stranger)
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

  # Bug: an inbox that kept an old conversation of the group from before .178, where .178 left the
  # group off, was turned on by the restore, and its agents saw the group (#1097).
  # Decided by Gabriel on 10/12/2026.
  context 'when the installation ran v3 before the upgrade' do
    before { InstallationConfig.create!(name: described_class::V3_BEFORE_UPGRADE, value: true) }

    it 'leaves off an inbox that .178 left off, even with an old conversation of the group' do
      Whatsapp::Groups::Enable.new(contact_inbox: first_row.reload).perform
      thread_in(second_row, last_activity_at: 1.week.ago)

      restore

      expect(first_row.reload).to be_group_enabled
      expect(second_row.reload).not_to be_group_enabled
    end

    # .178 turned every group off, and no group turned on there leaves no system inbox to go by.
    it 'turns nothing on for a group no inbox turned on in .178' do
      thread_in(first_row, last_activity_at: 1.week.ago)

      restore

      expect([first_row.reload, second_row.reload]).to all(satisfy { |row| !row.group_enabled? })
    end
  end

  # Bug: a group whose only conversation in the system inbox was opened there by hand on .177.1 had
  # nothing to merge, so it stayed typed as an individual one that no agent of a real inbox could open.
  it 'types the lone conversation opened by hand in the system inbox as the group one' do
    turned_on_in_v3
    by_hand = written_by_interim(:conversation, inbox: system_inbox, contact: group_contact, contact_inbox: system_row, group_type: :individual)

    restore

    expect(by_hand.reload).to be_group_type_group
    expect(Conversation.where(contact_id: group_contact.id).sole).to eq(by_hand)
  end

  # Bug: a conversation opened by hand on .177.1 could hang off a second row of the system inbox,
  # with a generated source id, which no reply could be sent to and no delivery looked under.
  it 'files the conversation kept under the group row of the system inbox' do
    turned_on_in_v3
    stray_row = create(:contact_inbox, contact: group_contact, inbox: system_inbox, source_id: SecureRandom.uuid)
    by_hand = written_by_interim(:conversation, inbox: system_inbox, contact: group_contact, contact_inbox: stray_row, group_type: :individual)

    restore

    expect(by_hand.reload.contact_inbox).to eq(system_row)
    expect(by_hand).to be_group_type_group
  end

  # Bug: a delivery that arrived before the restore retyped that conversation as the group's but left
  # it under the generated row, and with nothing else to merge the restore never picked it again.
  it 'files the conversation kept under a generated row even once a delivery has typed it' do
    turned_on_in_v3
    stray_row = create(:contact_inbox, contact: group_contact, inbox: system_inbox, source_id: SecureRandom.uuid)
    retyped = written_by_interim(:conversation, inbox: system_inbox, contact: group_contact, contact_inbox: stray_row, group_type: :group)

    restore

    expect(retyped.reload.contact_inbox).to eq(system_row)
    restore
    expect(retyped.reload.contact_inbox).to eq(system_row)
  end

  # The Community path: .156 had the owner model (one conversation in the owner inbox, a filing
  # boundary on its row), .157 moved it to v3 and .156.1 went back to filing in the owner's old
  # conversation, with messages other inboxes delivered stamped as theirs.
  context 'when the group came from the owner model through .157 and .156.1' do
    let(:owner_thread) { thread_in(first_row, last_activity_at: 2.days.ago) }

    before do
      first_row.update_columns(group_filed_since: 3.days.ago) # rubocop:disable Rails/SkipsModelValidations
      owner_thread
      turned_on_in_v3
    end

    it 'keeps one conversation with the owner era, v3 and the interim, each message once' do
      at_owner = message_in(owner_thread, source_id: 'WA-O1', sender: participant, content: 'na dona',
                                          content_attributes: { 'group_delivered_by_inbox_id' => second_inbox.id })
      in_v3 = message_in(system_thread, source_id: 'WA-V3', sender: participant, content: 'na v3')
      message_in(system_thread, source_id: 'WA-DUP', sender: participant, content: 'nas duas')
      after_back = message_in(owner_thread, source_id: 'WA-I1', sender: participant, content: 'na interina')
      message_in(owner_thread, source_id: 'WA-DUP', sender: participant, content: 'nas duas')

      restore

      thread = group_threads.sole
      expect(thread.messages.where(source_id: 'WA-DUP').count).to eq(1)
      expect(thread.messages.pluck(:id)).to include(at_owner.id, in_v3.id, after_back.id)
      expect(at_owner.reload.content_attributes['group_delivered_by_inbox_id']).to eq(second_inbox.id)
    end
  end
end
