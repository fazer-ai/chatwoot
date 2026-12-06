require 'rails_helper'

# Three holes the review of #1050 left open (#1064): a message the API writes with a provider id,
# a schedule removed by someone who could not change it, and the group's other inboxes named to an
# agent who does not see them.
describe 'WhatsApp group access follow-ups', type: :request do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent_x) { agent_of(inbox_x) }
  let(:agent_y) { agent_of(inbox_y) }
  let(:agent_xy) { agent_of(inbox_x, inbox_y) }
  let(:json) { { 'Content-Type' => 'application/json' } }
  let(:base) { "/api/v1/accounts/#{account.id}/conversations/#{group_conversation.display_id}" }

  before do
    stub_request(:post, %r{\.baileys\.test/connections/\+?\d+/send-message})
      .to_return(status: 200, body: { data: { key: { id: 'WA-SENT' } } }.to_json, headers: json)
    group_on_in(inbox_x, inbox_y)
  end

  describe 'a message the API writes with a provider id' do
    def post_message(user, **params)
      post "#{base}/messages", params: { content: 'oi', message_type: 'outgoing', **params }, headers: user.create_new_auth_token, as: :json
    end

    it 'is held to the send rule, so it cannot name a number the sender has no access to' do
      expect { post_message(agent_x, source_id: 'EXT-1', send_as_inbox_id: inbox_y.id) }.not_to change(Message.outgoing, :count)
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it 'cannot name an inbox of another account' do
      other = create(:inbox, account: create(:account))

      expect { post_message(admin, source_id: 'EXT-2', send_as_inbox_id: other.id) }.not_to change(Message.outgoing, :count)
      expect(response).not_to have_http_status(:success)
    end

    it 'is still taken through a number the sender has' do
      post_message(agent_x, source_id: 'EXT-3', send_as_inbox_id: inbox_x.id)

      expect(response).to have_http_status(:success)
      expect(Message.find_by!(source_id: 'EXT-3').sent_via_inbox_id).to eq(inbox_x.id)
    end

    it 'is written as the provider reported it when the session echoes a message sent from the phone' do
      deliver(inbox_y, group_message('PHONE-Y', from_me: true, author: nil))

      expect(group_conversation.messages.find_by!(source_id: 'PHONE-Y').sent_via_inbox_id).to eq(inbox_y.id)
    end
  end

  describe 'a message naming an inbox of another account' do
    it 'is invalid whoever writes it' do
      other = create(:inbox, account: create(:account))
      message = group_conversation.messages.new(account: account, inbox: system_inbox, message_type: :outgoing, content: 'oi',
                                                source_id: 'WA-OTHER', sent_via_inbox_id: other.id, provider_ingested: true)

      expect(message).not_to be_valid
      expect(message.errors[:sent_via_inbox_id]).to be_present
    end
  end

  describe 'removing a scheduled message' do
    def schedule(user, **extra)
      post "#{base}/scheduled_messages", params: { content: 'lembrete', status: 'pending', scheduled_at: 5.minutes.from_now.iso8601, **extra },
                                         headers: user.create_new_auth_token, as: :json
      ScheduledMessage.last
    end

    it 'is refused for someone who sees the group only through another number' do
      scheduled = schedule(agent_x)

      delete "#{base}/scheduled_messages/#{scheduled.id}", headers: agent_y.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(ScheduledMessage.exists?(scheduled.id)).to be(true)
    end

    it 'keeps the attachment when the removal is refused' do
      scheduled = schedule(agent_x)
      scheduled.attachment.attach(io: StringIO.new('x'), filename: 'a.txt', content_type: 'text/plain')

      delete "#{base}/scheduled_messages/#{scheduled.id}", headers: agent_y.create_new_auth_token, as: :json

      expect(scheduled.reload.attachment).to be_attached
    end

    it 'is taken from its author and from someone else with the number' do
      first = schedule(agent_x)
      second = schedule(agent_x)

      delete "#{base}/scheduled_messages/#{first.id}", headers: agent_x.create_new_auth_token, as: :json
      expect(response).to have_http_status(:success)
      delete "#{base}/scheduled_messages/#{second.id}", headers: agent_xy.create_new_auth_token, as: :json
      expect(response).to have_http_status(:success)
      expect(ScheduledMessage.where(id: [first.id, second.id])).to be_empty
    end
  end

  describe 'cancelling once the group can no longer send through the number' do
    def schedule_series(user, **extra)
      post "#{base}/recurring_scheduled_messages",
           params: { content: 'diário', status: 'active', recurrence_rule: { frequency: 'daily', interval: 1, end_type: 'never' },
                     scheduled_at: 5.minutes.from_now.iso8601, **extra },
           headers: user.create_new_auth_token, as: :json
      RecurringScheduledMessage.last
    end

    def schedule(user, **extra)
      post "#{base}/scheduled_messages", params: { content: 'lembrete', status: 'pending', scheduled_at: 5.minutes.from_now.iso8601, **extra },
                                         headers: user.create_new_auth_token, as: :json
      ScheduledMessage.last
    end

    it 'lets an administrator stop a series and remove a schedule after the group is turned off everywhere' do
      series = schedule_series(agent_x)
      scheduled = schedule(agent_x)
      group_off_in(inbox_x)
      group_off_in(inbox_y)

      delete "#{base}/recurring_scheduled_messages/#{series.id}", headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:success)
      expect(series.reload).not_to be_active

      delete "#{base}/scheduled_messages/#{scheduled.id}", headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:success)
      expect(ScheduledMessage.exists?(scheduled.id)).to be(false)
    end

    it 'lets an administrator, and the author, stop a series whose sending inbox was deleted' do
      by_admin = schedule_series(agent_xy, send_as_inbox_id: inbox_x.id)
      by_author = schedule_series(agent_xy, send_as_inbox_id: inbox_x.id)
      scheduled = schedule(agent_xy, send_as_inbox_id: inbox_x.id)
      expect([by_admin, by_author, scheduled].map(&:sent_via_inbox_id)).to all(eq(inbox_x.id))
      stub_request(:delete, %r{x\.baileys\.test/connections/}).to_return(status: 200, body: '{}', headers: json)
      inbox_x.destroy!

      delete "#{base}/recurring_scheduled_messages/#{by_admin.id}", headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:success)
      expect(by_admin.reload).not_to be_active

      delete "#{base}/recurring_scheduled_messages/#{by_author.id}", headers: agent_xy.create_new_auth_token, as: :json
      expect(response).to have_http_status(:success)
      expect(by_author.reload).not_to be_active

      delete "#{base}/scheduled_messages/#{scheduled.id}", headers: agent_y.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body['error']).to eq(I18n.t('errors.scheduled_messages.cancel_not_allowed'))
    end

    it 'lets someone with access to the number cancel after the number left the group, and still not someone without it' do
      series = schedule_series(agent_x)
      row_in(inbox_x).mark_group_left!

      delete "#{base}/recurring_scheduled_messages/#{series.id}", headers: agent_y.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      delete "#{base}/recurring_scheduled_messages/#{series.id}", headers: agent_xy.create_new_auth_token, as: :json
      expect(response).to have_http_status(:success)
      expect(series.reload).not_to be_active
    end
  end

  describe 'cancelling a recurring series' do
    def schedule_series(user)
      post "#{base}/recurring_scheduled_messages",
           params: { content: 'diário', status: 'active', recurrence_rule: { frequency: 'daily', interval: 1, end_type: 'never' },
                     scheduled_at: 5.minutes.from_now.iso8601 },
           headers: user.create_new_auth_token, as: :json
      RecurringScheduledMessage.last
    end

    it 'is refused for someone who sees the group only through another number' do
      series = schedule_series(agent_x)

      delete "#{base}/recurring_scheduled_messages/#{series.id}", headers: agent_y.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(series.reload).to be_active
      expect(series.scheduled_messages.pending.count).to eq(1)
    end

    it 'is taken from its author' do
      series = schedule_series(agent_x)

      delete "#{base}/recurring_scheduled_messages/#{series.id}", headers: agent_x.create_new_auth_token, as: :json

      expect(response).to have_http_status(:success)
      expect(series.reload).not_to be_active
    end
  end

  describe 'the inboxes a group conversation is seen through' do
    def audience_for(user)
      get base, headers: user.create_new_auth_token, as: :json
      response.parsed_body['audience_inbox_ids']
    end

    it 'names to an agent only the inboxes the agent sees, and the system inbox' do
      expect(audience_for(agent_x)).to contain_exactly(system_inbox.id, inbox_x.id)
      expect(audience_for(agent_xy)).to contain_exactly(system_inbox.id, inbox_x.id, inbox_y.id)
    end

    it 'names every inbox to an administrator' do
      expect(audience_for(admin)).to contain_exactly(system_inbox.id, inbox_x.id, inbox_y.id)
    end

    it 'names in the notification list only the inboxes the agent sees' do
      create(:notification, account: account, user: agent_x, primary_actor: group_conversation, notification_type: 'conversation_mention')

      get "/api/v1/accounts/#{account.id}/notifications", headers: agent_x.create_new_auth_token, as: :json

      row = response.parsed_body.dig('data', 'payload').find { |item| item['primary_actor_id'] == group_conversation.id }
      expect(row.dig('primary_actor', 'audience_inbox_ids')).to contain_exactly(system_inbox.id, inbox_x.id)
    end

    it 'names in the conversation list only the inboxes the agent sees' do
      get "/api/v1/accounts/#{account.id}/conversations", params: { status: 'all' }, headers: agent_x.create_new_auth_token, as: :json

      row = response.parsed_body.dig('data', 'payload').find { |conversation| conversation['id'] == group_conversation.display_id }
      expect(row['audience_inbox_ids']).to contain_exactly(system_inbox.id, inbox_x.id)
    end
  end

  describe 'what a broadcast tells each agent' do
    def received_by(token, event, data)
      payloads = {}
      allow(ActionCable.server).to receive(:broadcast) { |member, payload| payloads[member] = payload[:data] }
      ActionCableBroadcastJob.perform_now([agent_x.pubsub_token, agent_xy.pubsub_token, admin.pubsub_token], event, data)
      payloads.fetch(token)
    end

    let(:conversation_data) { group_conversation.push_event_data.merge(account_id: account.id) }

    it 'names to each agent only the inboxes that agent sees' do
      x_payload = received_by(agent_x.pubsub_token, 'conversation.updated', conversation_data)
      expect(x_payload[:audience_inbox_ids]).to contain_exactly(system_inbox.id, inbox_x.id)

      xy_payload = received_by(agent_xy.pubsub_token, 'conversation.updated', conversation_data)
      expect(xy_payload[:audience_inbox_ids]).to contain_exactly(system_inbox.id, inbox_x.id, inbox_y.id)

      admin_payload = received_by(admin.pubsub_token, 'conversation.updated', conversation_data)
      expect(admin_payload[:audience_inbox_ids]).to contain_exactly(system_inbox.id, inbox_x.id, inbox_y.id)
    end

    it 'narrows the conversation a typing event carries too' do
      data = { conversation: group_conversation.push_event_data, user: agent_xy.push_event_data, account_id: account.id }

      payload = received_by(agent_x.pubsub_token, 'conversation.typing_on', data)
      expect(payload[:conversation][:audience_inbox_ids]).to contain_exactly(system_inbox.id, inbox_x.id)
    end

    it 'narrows the conversation a notification carries' do
      notification = create(:notification, account: account, user: agent_x, primary_actor: group_conversation,
                                           notification_type: 'conversation_mention')
      data = { notification: notification.push_event_data, unread_count: 1, count: 1, account_id: account.id }

      payload = received_by(agent_x.pubsub_token, 'notification.created', data)
      expect(payload[:notification][:primary_actor][:audience_inbox_ids]).to contain_exactly(system_inbox.id, inbox_x.id)
    end

    it 'leaves a custom attribute that happens to share the name alone' do
      data = conversation_data.merge(custom_attributes: { 'audience_inbox_ids' => [999] })

      payload = received_by(agent_x.pubsub_token, 'conversation.mentioned', data)
      expect(payload[:custom_attributes]).to eq('audience_inbox_ids' => [999])
      expect(payload[:audience_inbox_ids]).to contain_exactly(system_inbox.id, inbox_x.id)
    end

    it 'leaves an event about anything else as it was' do
      data = { id: 1, content: 'oi', account_id: account.id }

      expect(received_by(agent_x.pubsub_token, 'message.created', data)).to eq(data)
    end
  end
end
