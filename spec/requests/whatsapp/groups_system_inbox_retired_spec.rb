require 'rails_helper'

# Checkpoint 4 of the move to replicas (#1138): the account's WhatsApp groups system inbox is no
# longer a place anyone works in. A group is answered in its replica of each inbox, and the
# conversation the system inbox kept for it before the move stays in the database for a rollback
# only: nobody sees it, administrators included, nothing is written into it through the app, and no
# event about it reaches a dashboard.
describe 'WhatsApp groups system inbox retired', type: :request do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent_x) { agent_of(inbox_x) }
  let(:base) { "/api/v1/accounts/#{account.id}" }
  let(:kept) { Conversation.find_by!(inbox: system_inbox, contact: group_contact) }

  # A group the system inbox held, moved to its replicas by the checkpoint 3 migration, as on an
  # installation upgraded from .159.
  before do
    [inbox_x, inbox_y].each_with_index { |inbox, index| deliver(inbox, group_message("SEED#{index}", at: 1.minute.ago)) }
    Whatsapp::Groups::SystemInbox.row_for!(group_contact)
    [inbox_x, inbox_y].each { |inbox| Whatsapp::Groups::Enable.new(contact_inbox: row_in(inbox)).perform }
    deliver(inbox_x, group_message('KEPT1', text: 'segredo antigo', at: 30.seconds.from_now))
    kept
    Whatsapp::Groups::ReplicaMigration.new.perform
    Whatsapp::Groups::Replicas.forget(group_contact)
  end

  def replica(inbox) = Conversation.group_replicas.find_by!(inbox: inbox, contact_id: group_contact.id)

  def read(path, user, params = {})
    get path, params: params, headers: user.create_new_auth_token, as: :json
    response
  end

  it 'leaves the system conversation where it was and moves the group to a replica in each inbox' do
    expect(kept.reload.inbox).to eq(system_inbox)
    expect(WhatsappGroupReplicaMigration.exists?(group_contact_id: group_contact.id)).to be(true)
    expect([replica(inbox_x), replica(inbox_y)].map(&:inbox)).to eq([inbox_x, inbox_y])
  end

  describe 'who sees it' do
    # The list shows a group once, through one of its replicas (Whatsapp::Groups::Consolidation).
    it 'lists it for nobody, administrators included, and lists the group through a replica' do
      { admin => [inbox_x, inbox_y], agent_x => [inbox_x] }.each do |user, inboxes|
        listed = read("#{base}/conversations", user, status: 'all').parsed_body.dig('data', 'payload').pluck('id')
        expect(listed).not_to include(kept.display_id)
        expect(listed).to contain_exactly(satisfy { |id| inboxes.map { |inbox| replica(inbox).display_id }.include?(id) })
      end
    end

    it 'answers for it as for a conversation that does not exist, to anyone' do
      [admin, agent_x].each do |user|
        expect(read("#{base}/conversations/#{kept.display_id}", user)).to have_http_status(:not_found)
        expect(read("#{base}/conversations/#{kept.display_id}/messages", user)).to have_http_status(:not_found)
      end
      expect(read("#{base}/conversations/#{replica(inbox_x).display_id}", agent_x)).to have_http_status(:success)
    end

    it 'is out of the account scopes every list and report reads' do
      expect(account.conversations).not_to include(kept)
      expect(account.messages.where(conversation_id: kept.id)).to be_empty
      expect(ConversationPolicy.new({ user: admin, account: account, account_user: admin.account_users.first }, kept).show?).to be(false)
    end

    it 'finds nothing of it in search' do
      [admin, agent_x].each do |user|
        found = read("#{base}/conversations/search", user, q: 'segredo').parsed_body['payload'].pluck('id')
        expect(found).not_to include(kept.display_id)
        messages = read("#{base}/search/messages", user, q: 'segredo').parsed_body.dig('payload', 'messages').to_a
        expect(messages.pluck('conversation_id')).not_to include(kept.display_id, kept.id)
      end
    end

    it 'lists no system inbox, and answers for it as for an inbox that does not exist' do
      ids = read("#{base}/inboxes", admin).parsed_body['payload'].pluck('id')
      expect(ids).not_to include(system_inbox.id)
      expect(read("#{base}/inboxes/#{system_inbox.id}", admin)).to have_http_status(:not_found)
    end

    # The system conversation's own metrics from before the move count nowhere: a group counts by its replicas.
    it 'counts none of its reporting events, and keeps an event with no inbox' do
      held = create(:reporting_event, account: account, inbox: system_inbox, conversation: kept, name: 'conversation_resolved', value: 60)
      moved = create(:reporting_event, account: account, inbox: inbox_x, conversation: replica(inbox_x), name: 'conversation_resolved', value: 60)
      no_inbox = create(:reporting_event, account: account, inbox: nil, conversation: nil, name: 'conversation_bot_handoff', value: 0)
      merged = create(:reporting_event, account: account, inbox: inbox_y, conversation: kept, name: 'conversation_resolved', value: 60)
      expect(account.reporting_events).to contain_exactly(moved, no_inbox)
      expect(account.reporting_events).not_to include(held, merged)

      range = { metric: 'resolutions_count', type: 'account', since: 1.day.ago.to_i.to_s, until: 1.day.from_now.to_i.to_s }
      expect(read("/api/v2/accounts/#{account.id}/reports", admin, range).parsed_body.sum { |point| point['value'].to_i }).to eq(1)
    end

    # Every dimension, not only the account: an agent's report and its drilldown read the agent's own rows.
    it 'counts none of its reporting events in an agent report or its drilldown' do
      create(:reporting_event, account: account, inbox: system_inbox, conversation: kept, user: agent_x, name: 'conversation_resolved', value: 60)
      moved = create(:reporting_event, account: account, inbox: inbox_x, conversation: replica(inbox_x), user: agent_x,
                                       name: 'conversation_resolved', value: 60)
      range = { metric: 'resolutions_count', type: 'agent', id: agent_x.id, since: 1.day.ago.to_i.to_s, until: 1.day.from_now.to_i.to_s }

      expect(read("/api/v2/accounts/#{account.id}/reports", admin, range).parsed_body.sum { |point| point['value'].to_i }).to eq(1)
      drilldown = V2::Reports::DrilldownBuilder.new(account, range.merge(bucket_timestamp: moved.created_at.beginning_of_day.to_i.to_s,
                                                                         group_by: 'day', timezone_offset: 0))
      expect(drilldown.send(:reporting_event_scope).map(&:id)).to eq([moved.id])
    end

    # An index document written before the move lists the inboxes the message was seen through, so an
    # agent's inbox filter in the advanced search can still match it.
    it 'drops its messages from advanced search hits, for an agent too' do
      hidden = kept.messages.where(content: 'segredo antigo').first!
      shown = replica(inbox_x).messages.first!
      [admin, agent_x].each do |user|
        search = SearchService.new(current_user: user, current_account: account, params: { q: 'segredo' }, search_type: 'Message')
        allow(search).to receive(:advanced_search).and_return(Message.where(id: [hidden.id, shown.id]))

        expect(search.send(:advanced_search_with_fallback).map(&:id)).to eq([shown.id])
      end
    end

    it 'has no system inbox row in the outgoing messages by inbox' do
      range = { since: 1.day.ago.to_i.to_s, until: 1.day.from_now.to_i.to_s, group_by: 'inbox' }
      rows = read("/api/v2/accounts/#{account.id}/reports/outgoing_messages_count", admin, range).parsed_body
      expect(rows.pluck('id')).not_to include(system_inbox.id)
    end
  end

  describe 'writing into it' do
    it 'takes no message through the API, from an administrator either' do
      expect do
        post "#{base}/conversations/#{kept.display_id}/messages", params: { content: 'oi' }, headers: admin.create_new_auth_token, as: :json
      end.not_to change(Message, :count)
      expect(response).to have_http_status(:not_found)
    end

    it 'refuses an outgoing message or a note written into it by any path' do
      [{ message_type: :outgoing }, { message_type: :outgoing, private: true }].each do |attrs|
        message = Message.new(account: account, inbox: system_inbox, conversation: kept, content: 'oi', sender: admin, **attrs)
        expect(message).not_to be_valid
        expect(message.errors[:base]).to eq([I18n.t('errors.whatsapp.group_thread_moved')])
      end
    end

    it 'refuses a reply into a group the system inbox still holds, and takes what the provider reports' do
      other_jid = %w[120363000000000099 g.us].join('@')
      held = create(:contact, account: account, identifier: other_jid, group_type: :group, name: 'Pendente')
      row = Whatsapp::Groups::SystemInbox.row_for!(held)
      thread = create(:conversation, account: account, inbox: system_inbox, contact: held, contact_inbox: row, group_type: :group)

      reply = Message.new(account: account, inbox: system_inbox, conversation: thread, content: 'oi', sender: admin, message_type: :outgoing)
      expect(reply).not_to be_valid
      expect(reply.errors[:base]).to eq([I18n.t('errors.whatsapp.send_as_not_allowed')])

      echo = Message.new(account: account, inbox: system_inbox, conversation: thread, content: 'do celular', message_type: :outgoing,
                         source_id: 'ECHO-1', provider_ingested: true)
      expect(echo).to be_valid
    end

    # Its inbox's Api channel would hand a message to the email notification: the job sends nothing there.
    it 'sends nothing from it on a reply job, and fails a reply an older release queued there' do
      echo = Message.new(account: account, inbox: system_inbox, conversation: kept, content: 'do celular', message_type: :outgoing,
                         source_id: 'ECHO-2')
      queued = Message.new(account: account, inbox: system_inbox, conversation: kept, content: 'antes', message_type: :outgoing, sender: admin)
      [echo, queued].each { |message| message.save!(validate: false) }
      allow(Messages::SendEmailNotificationService).to receive(:new).and_call_original

      [echo, queued].each { |message| SendReplyJob.new.perform(message.id) }

      expect(Messages::SendEmailNotificationService).not_to have_received(:new)
      expect(echo.reload.status).not_to eq('failed')
      expect(queued.reload.status).to eq('failed')
    end

    # A group the upgrade has not moved yet still receives there, and its inbox is no inbox a rule names.
    it 'is matched by no automation rule, without marking the rule broken' do
      rule = create(:automation_rule, account: account, event_name: 'message_created',
                                      conditions: [{ 'attribute_key' => 'inbox_id', 'filter_operator' => 'not_equal_to', 'values' => [inbox_y.id],
                                                     'query_operator' => nil }],
                                      actions: [{ 'action_name' => 'add_label', 'action_params' => ['x'] }])

      expect(AutomationRules::ConditionsFilterService.new(rule, kept, {}).perform).to be(false)
      expect(AutomationRules::ConditionsFilterService.new(rule, replica(inbox_x), {}).perform).to be_present
      expect(rule.reload).to be_active
    end
  end

  describe 'events' do
    it 'sends no dashboard event about it, to an administrator either' do
      admin
      allow(ActionCableBroadcastJob).to receive(:perform_later)

      ActionCableListener.instance.conversation_updated(Events::Base.new(:'conversation.updated', Time.zone.now, conversation: kept))

      expect(ActionCableBroadcastJob).not_to have_received(:perform_later).with(include(admin.pubsub_token), anything, anything)
    end

    # An event an older worker queued about it, of any shape, reaches no one.
    it 'sends nothing from a queued creation, typing or notification about it' do
      allow(ActionCable.server).to receive(:broadcast)
      notification = create(:notification, account: account, user: admin, primary_actor: kept, notification_type: :conversation_mention)
      payloads = { 'conversation.created' => kept.push_event_data.merge(account_id: account.id),
                   'conversation.typing_on' => { conversation: kept.push_event_data, account_id: account.id },
                   'notification.created' => { notification: notification.push_event_data, unread_count: 1, count: 1, account_id: account.id } }

      payloads.each { |event, data| ActionCableBroadcastJob.new.perform([admin.pubsub_token], event, data) }
      expect(ActionCable.server).not_to have_received(:broadcast)

      ActionCableBroadcastJob.new.perform([admin.pubsub_token], 'conversation.created',
                                          replica(inbox_x).push_event_data.merge(account_id: account.id))
      expect(ActionCable.server).to have_received(:broadcast).once
    end

    # A notification stored before the move is about a conversation nobody opens now.
    it 'lists, fetches and delivers no notification about it, to an administrator either' do
      hidden = create(:notification, account: account, user: admin, primary_actor: kept, notification_type: :conversation_mention)
      shown = create(:notification, account: account, user: admin, primary_actor: replica(inbox_x), notification_type: :conversation_mention)
      allow(Notification::EmailNotificationService).to receive(:new).and_call_original

      listed = read("#{base}/notifications", admin).parsed_body.dig('data', 'payload').pluck('id')
      expect(listed).to include(shown.id)
      expect(listed).not_to include(hidden.id)
      patch "#{base}/notifications/#{hidden.id}", params: { read_at: Time.current }, headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:not_found)
      Notification::EmailNotificationJob.new.perform(hidden)
      expect(Notification::EmailNotificationService).not_to have_received(:new)
    end

    # A group the upgrade has not moved yet still receives there: nothing of it leaves the app.
    it 'sends nothing about it to webhooks, integration hooks or Slack unfurls' do
      create(:webhook, account: account, url: 'https://example.com/hook', subscriptions: %w[message_created conversation_updated])
      hook = create(:integrations_hook, account: account, app_id: 'slack')
      message = kept.messages.last
      event = Events::Base.new('message.created', Time.zone.now, message: message)

      expect { WebhookListener.instance.message_created(event) }.not_to have_enqueued_job(WebhookJob)
      expect { HookListener.instance.message_created(event) }.not_to have_enqueued_job(HookJob)
      expect do
        WebhookListener.instance.conversation_updated(Events::Base.new('conversation.updated', Time.zone.now, conversation: kept))
      end.not_to have_enqueued_job(WebhookJob)
      unfurl = Integrations::Slack::SlackLinkUnfurlService.new(params: {}, integration_hook: hook)
      expect(unfurl.send(:find_conversation_by_id, kept.display_id)).to be_nil
      expect(unfurl.send(:find_conversation_by_id, replica(inbox_x).display_id)).to eq(replica(inbox_x))
    end

    # An update queued before the group moved runs after it.
    it 'sends nothing from an update queued before, and still fails one for a conversation that is gone' do
      allow(ActionCable.server).to receive(:broadcast)

      ActionCableBroadcastJob.new.perform([admin.pubsub_token], 'conversation.updated', { account_id: account.id, id: kept.display_id })

      expect(ActionCable.server).not_to have_received(:broadcast)
      expect do
        ActionCableBroadcastJob.new.perform([admin.pubsub_token], 'conversation.updated', { account_id: account.id, id: 0 })
      end.to raise_error(ActiveRecord::RecordNotFound)
    end
  end
end
