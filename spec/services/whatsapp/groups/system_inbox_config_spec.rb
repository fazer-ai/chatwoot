require 'rails_helper'

# Nothing configured on a real inbox reaches a WhatsApp group's conversation once it is kept in the
# account's hidden system inbox (#1050 B), and the conversation is seen, counted and reported the
# way the contract says (C, M4).
describe 'WhatsApp groups system inbox configuration and visibility' do # rubocop:disable RSpec/DescribeClass
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:agent_x) { agent_of(inbox_x) }
  let(:agent_y) { agent_of(inbox_y) }
  let(:agent_z) { agent_of(create(:inbox, account: account)) }
  let(:admin) { create(:user, account: account, role: :administrator) }

  describe 'the system inbox' do
    before { group_on_in(inbox_x) }

    it '[M1] [A19] [B1] is an API inbox with no members, bot, assignment, greeting, CSAT or working hours' do
      expect(system_inbox).to have_attributes(
        whatsapp_groups_system: true, name: system_inbox.account.name, enable_auto_assignment: false,
        greeting_enabled: false, csat_survey_enabled: false, working_hours_enabled: false, lock_to_single_conversation: true
      )
      expect(system_inbox.channel).to be_a(Channel::Api)
      expect(system_inbox.channel.webhook_url).to be_blank
      expect(system_inbox.inbox_members).to be_empty
      expect(system_inbox.agent_bot).to be_nil
      expect(system_inbox.api?).to be(false)
    end

    it '[M1] is one per account, found again rather than created twice' do
      expect(Whatsapp::Groups::SystemInbox.for!(account)).to eq(system_inbox)
      expect(Inbox.where(account: account, whatsapp_groups_system: true).count).to eq(1)
    end

    it '[M2] is out of Account#inboxes and in Account#inboxes_with_system' do
      expect(account.inboxes).not_to include(system_inbox)
      expect(account.inboxes_with_system).to include(system_inbox)
      expect(account.whatsapp_groups_inbox).to eq(system_inbox)
    end

    it '[C16] does not count against the plan, and is created with the account at its limit' do
      other = create(:account)
      allow(other).to receive(:usage_limits).and_return({ inboxes: 0 })
      expect { Whatsapp::Groups::SystemInbox.for!(other) }.to change { Inbox.where(account: other).count }.by(1)
      expect(other.inboxes.count).to eq(0)
    end
  end

  describe 'per-inbox configuration' do
    it '[B1] auto-assignment on in X does not assign the group' do
      inbox_x.update!(enable_auto_assignment: true)
      agent_x
      group_on_in(inbox_x)
      deliver(inbox_x, group_message('B1'))

      expect(group_conversation.reload.assignee).to be_nil
    end

    it '[B2] a manual assignment works outside the working hours of X' do
      inbox_x.update!(working_hours_enabled: true)
      group_on_in(inbox_x)
      group_conversation.update!(assignee: agent_x)
      expect(group_conversation.reload.assignee).to eq(agent_x)
    end

    it '[B9] [B11] a bot on X gets no event of the group' do
      bot = create(:agent_bot, outgoing_url: 'https://bot.test/hook')
      create(:agent_bot_inbox, inbox: inbox_x, agent_bot: bot)
      hook = stub_request(:post, 'https://bot.test/hook')
      group_on_in(inbox_x)
      perform_enqueued_jobs { deliver(inbox_x, group_message('B9')) }

      expect(hook).not_to have_been_made
    end

    it '[B14] an out-of-office reply on X sends nothing to the group' do
      inbox_x.update!(working_hours_enabled: true, out_of_office_message: 'fechado', greeting_enabled: true, greeting_message: 'oi')
      group_on_in(inbox_x)
      perform_enqueued_jobs { deliver(inbox_x, group_message('B14')) }

      expect(group_conversation.messages.where(message_type: :template)).to be_empty
      expect(group_conversation.messages.outgoing.where(content: %w[fechado oi])).to be_empty
    end

    it '[B15] resolving the group with CSAT on in X records no survey' do
      inbox_x.update!(csat_survey_enabled: true)
      group_on_in(inbox_x)
      perform_enqueued_jobs { group_conversation.resolved! }

      expect(group_conversation.messages.where(content_type: :input_csat)).to be_empty
    end

    it '[B10] a participant reopens a resolved group, a message typed on a phone of the account does not' do
      group_on_in(inbox_x)
      group_conversation.resolved!
      deliver(inbox_x, group_message('B10-OWN', from_me: true, at: 2.minutes.from_now))
      expect(group_conversation.reload).to be_resolved

      deliver(inbox_x, group_message('B10-THEM', at: 3.minutes.from_now))
      expect(group_conversation.reload).to be_open
    end

    it '[B21] [B22] a webhook of X does not fire for the group, an account webhook does' do
      account_hook = create(:webhook, account: account, inbox: nil, url: 'https://account.test/hook', subscriptions: ['message_created'])
      inbox_hook = create(:webhook, account: account, inbox: inbox_x, url: 'https://inbox.test/hook', subscriptions: ['message_created'])
      group_on_in(inbox_x)
      perform_enqueued_jobs(except: WebhookJob) { deliver(inbox_x, group_message('B21')) }

      expect(WebhookJob).to have_been_enqueued.with(account_hook.url, hash_including(event: 'message_created'), :account_webhook, anything)
      expect(WebhookJob).not_to have_been_enqueued.with(inbox_hook.url, any_args)
    end

    it '[A15] an automation that sends a message records nothing in the group and calls no provider' do
      group_on_in(inbox_x)
      rule = create(:automation_rule, account: account, event_name: 'message_created',
                                      conditions: [{ attribute_key: 'message_type', filter_operator: 'equal_to', values: ['incoming'],
                                                     query_operator: nil }],
                                      actions: [{ action_name: 'send_message', action_params: ['automático'] },
                                                { action_name: 'send_attachment', action_params: [] }])
      # Skipped before any message is built: not refused by the message rule and reported as an error.
      expect(ChatwootExceptionTracker).not_to receive(:new)
      AutomationRules::ActionService.new(rule, account, group_conversation).perform

      expect(group_conversation.messages.where(content: 'automático')).to be_empty
      expect(a_request(:post, /send-message/)).not_to have_been_made
    end

    # #1087 turned this around: the condition asks about the inboxes the group is on in.
    it '[B13] a rule on X matches the group on in X, a rule on the system inbox does not' do
      group_on_in(inbox_x)
      rule_for = lambda do |inbox|
        create(:automation_rule, account: account, event_name: 'conversation_updated',
                                 conditions: [{ attribute_key: 'inbox_id', filter_operator: 'equal_to', values: [inbox.id], query_operator: nil }],
                                 actions: [{ action_name: 'add_label', action_params: ['grupo'] }])
      end
      matches = ->(rule) { AutomationRules::ConditionsFilterService.new(rule, group_conversation, { changed_attributes: {} }).perform }

      expect(matches.call(rule_for.call(inbox_x))).to be_truthy
      expect(matches.call(rule_for.call(system_inbox))).to be_falsey
    end

    it '[A14] a scheduled message stores its number when scheduled, goes out through it, and fails with the reason once it cannot' do
      group_on_in(inbox_x, inbox_y)
      stub_request(:post, %r{\.baileys\.test/.*/send-message}).to_return(status: 200, body: { data: { key: { id: 'S1' } } }.to_json,
                                                                         headers: { 'Content-Type' => 'application/json' })
      both = agent_of(inbox_x, inbox_y)
      schedule = lambda do |content, via|
        create(:scheduled_message, account: account, conversation: group_conversation, inbox: system_inbox, author: both,
                                   content: content, scheduled_at: 1.minute.from_now, sent_via_inbox_id: via&.id)
      end
      run_due = lambda do |scheduled|
        scheduled.update_columns(scheduled_at: 1.minute.ago) # rubocop:disable Rails/SkipsModelValidations
        perform_enqueued_jobs(except: WebhookJob) { ScheduledMessages::SendScheduledMessageJob.perform_now(scheduled.id) }
        scheduled.reload
      end

      expect { schedule.call('sem número', nil) }.to raise_error(ActiveRecord::RecordInvalid)

      sent = run_due.call(schedule.call('agendada', inbox_y))
      expect(sent).to be_sent
      expect(sent.message.sent_via_inbox_id).to eq(inbox_y.id)

      later = schedule.call('agendada 2', inbox_y)
      row_in(inbox_y).mark_group_left!
      expect(run_due.call(later)).to have_attributes(status: 'failed', failure_reason: I18n.t('errors.whatsapp.send_as_no_longer_allowed'))
    end
  end

  describe 'conversation actions with no number' do
    before { group_on_in(inbox_x) }

    it '[M7] [A16] [A17] [A18] reads, typing and unread reach no channel in a group' do
      expect(group_conversation.inbox.channel).not_to respond_to(:read_messages)
      expect(group_conversation.inbox.channel).not_to respond_to(:toggle_typing_status)
      expect(group_conversation.inbox.channel).not_to respond_to(:unread_conversation)
      listener = ChannelListener.instance
      expect_any_instance_of(Channel::Whatsapp).not_to receive(:read_messages) # rubocop:disable RSpec/AnyInstance
      expect_any_instance_of(Channel::Whatsapp).not_to receive(:toggle_typing_status) # rubocop:disable RSpec/AnyInstance

      listener.messages_read(Events::Base.new('messages.read', Time.zone.now, conversation: group_conversation, last_seen_at: nil))
      listener.conversation_typing_on(Events::Base.new('conversation.typing_on', Time.zone.now, conversation: group_conversation,
                                                                                                user: agent_x, is_private: false))
    end

    it '[A20] subscribes to no presence for a group' do
      channel_x.update!(provider_config: channel_x.provider_config.merge('presence_subscribe' => true))
      expect_any_instance_of(Channel::Whatsapp).not_to receive(:presence_subscribe) # rubocop:disable RSpec/AnyInstance
      Conversations::PresenceSubscribeService.new(account, [group_conversation.display_id]).perform
    end
  end

  describe 'who sees it' do
    before do
      group_on_in(inbox_x, inbox_y)
      agent_x
      agent_y
      agent_z
      admin
    end

    def listed_for(user)
      Conversations::PermissionFilterService.new(account.conversations, user, account).perform
    end

    it '[M4] [C12] lists it for agents of the inboxes it is on in, for administrators, and for no one else' do
      expect(listed_for(agent_x)).to include(group_conversation)
      expect(listed_for(agent_y)).to include(group_conversation)
      expect(listed_for(admin)).to include(group_conversation)
      expect(listed_for(agent_z)).not_to include(group_conversation)
    end

    it '[s18] off in every inbox: administrators only' do
      group_off_in(inbox_x)
      group_off_in(inbox_y)
      expect(listed_for(agent_x)).not_to include(group_conversation)
      expect(listed_for(admin)).to include(group_conversation)
    end

    it '[C11] filtering by X shows the group to an agent of X' do
      Current.account = account
      result = ConversationFinder.new(agent_x, { inbox_id: inbox_x.id, status: 'all' }).perform
      expect(result[:conversations]).to include(group_conversation)
    ensure
      Current.reset
    end

    it '[B4] [B5] its notifications and broadcasts reach the agents of X and Y, not Z' do
      expect(group_conversation.audience_members).to include(agent_x, agent_y)
      expect(group_conversation.audience_members).not_to include(agent_z)
      expect(group_conversation.assignable_agents).to include(agent_x, agent_y, admin)
      expect(group_conversation.assignable_agents).not_to include(agent_z)
    end

    it '[C12] an agent of every real inbox still searches only what they see' do
      everywhere = agent_of(*account.inboxes)
      group_off_in(inbox_x)
      group_off_in(inbox_y)
      search = SearchService.new(current_user: everywhere, current_account: account, params: { q: 'oi' }, search_type: 'Message')
      expect(search.send(:should_skip_inbox_filtering?)).to be(false)
    end
  end

  describe 'reports' do
    it '[B23] never show the system inbox as a row, and count the group under no other inbox (#1091)' do
      group_on_in(inbox_x)
      deliver(inbox_x, group_message('REP1'))
      group_conversation.update!(created_at: 1.hour.ago)
      plain = create(:conversation, account: account, inbox: inbox_x, created_at: 1.hour.ago)

      report = V2::Reports::InboxSummaryBuilder.new(account: account, params: { since: 1.day.ago.to_i.to_s, until: 1.day.from_now.to_i.to_s })
                                               .build
      by_inbox = report.index_by { |row| row[:id] }

      expect(by_inbox).not_to have_key(system_inbox.id)
      expect(by_inbox[inbox_x.id][:conversations_count]).to eq(1)
      expect(plain.inbox_id).to eq(inbox_x.id)
    end
  end

  describe 'unread counts' do
    let(:store) { Conversations::UnreadCounts::Store }

    before do
      account.enable_features!('conversation_unread_counts')
      group_on_in(inbox_x, inbox_y)
      agent_x
      agent_y
      agent_z
      group_conversation.update!(agent_last_seen_at: 1.hour.ago)
    end

    after { store.clear_account!(account.id) }

    def counts(user) = Conversations::UnreadCounts::Counter.new(account: account, user: user).perform

    it '[B24] counts the group once for an agent of X and Y, under each of their inboxes, and not for Z' do
      both = agent_of(inbox_x, inbox_y)
      expect(counts(both)).to include(all_count: 1)
      expect(counts(both)[:inboxes]).to include(inbox_x.id.to_s => 1, inbox_y.id.to_s => 1)
      expect(counts(agent_z)).to include(all_count: 0)
    end
  end
end
