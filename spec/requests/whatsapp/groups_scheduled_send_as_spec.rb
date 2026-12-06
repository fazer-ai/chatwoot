require 'rails_helper'

# A message scheduled in a WhatsApp group's conversation (#1050) names, when it is scheduled, the
# number it will leave through, the way the composer's "Send as" does for a message sent now, and
# is held to the same rule (Whatsapp::Groups::SendAs.allowed?) again when it is due: a number that
# can no longer send it fails it with the reason, it never goes out through another number.
describe 'Scheduled messages in a WhatsApp group', type: :request do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent_x) { agent_of(inbox_x) }
  let(:agent_xy) { agent_of(inbox_x, inbox_y) }
  let(:json) { { 'Content-Type' => 'application/json' } }
  let(:base) { "/api/v1/accounts/#{account.id}/conversations/#{group_conversation.display_id}" }
  let!(:send_x) do
    stub_request(:post, %r{x\.baileys\.test/connections/\+?\d+/send-message})
      .to_return(status: 200, body: { data: { key: { id: 'WA-X' } } }.to_json, headers: json)
  end
  let!(:send_y) do
    stub_request(:post, %r{y\.baileys\.test/connections/\+?\d+/send-message})
      .to_return(status: 200, body: { data: { key: { id: 'WA-Y' } } }.to_json, headers: json)
  end

  before { group_on_in(inbox_x, inbox_y) }

  def schedule(user, **extra)
    post "#{base}/scheduled_messages", params: { content: 'lembrete', status: 'pending', scheduled_at: 5.minutes.from_now.iso8601, **extra },
                                       headers: user.create_new_auth_token, as: :json
  end

  def run_due(scheduled)
    scheduled.update_columns(scheduled_at: 1.minute.ago) # rubocop:disable Rails/SkipsModelValidations
    ScheduledMessages::SendScheduledMessageJob.perform_now(scheduled.id)
    scheduled.reload
  end

  describe 'scheduling' do
    it 'stores the number picked in the composer' do
      schedule(agent_xy, send_as_inbox_id: inbox_y.id)

      expect(response).to have_http_status(:success)
      expect(response.parsed_body['sent_via_inbox_id']).to eq(inbox_y.id)
      expect(ScheduledMessage.last.sent_via_inbox_id).to eq(inbox_y.id)
    end

    it 'stores the author\'s one possible number when none is picked' do
      schedule(agent_x)

      expect(response).to have_http_status(:success)
      expect(ScheduledMessage.last.sent_via_inbox_id).to eq(inbox_x.id)
    end

    it 'is refused with two possible numbers and none picked, saying why' do
      expect { schedule(agent_xy) }.not_to change(ScheduledMessage, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body['message']).to eq(I18n.t('errors.whatsapp.send_as_not_allowed'))
    end

    it 'is refused through a number the author has no access to' do
      expect { schedule(agent_x, send_as_inbox_id: inbox_y.id) }.not_to change(ScheduledMessage, :count)
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it 'is refused through the system inbox' do
      expect { schedule(admin, send_as_inbox_id: system_inbox.id) }.not_to change(ScheduledMessage, :count)
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it 'is refused for a pick that is not an id' do
      expect { schedule(agent_xy, send_as_inbox_id: "#{inbox_y.id}x") }.not_to change(ScheduledMessage, :count)
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it 'checks the number again when an edit changes it' do
      schedule(agent_xy, send_as_inbox_id: inbox_x.id)
      scheduled = ScheduledMessage.last
      agent_xy.inbox_members.find_by(inbox: inbox_y).destroy!

      patch "#{base}/scheduled_messages/#{scheduled.id}", params: { send_as_inbox_id: inbox_y.id }, headers: agent_xy.create_new_auth_token,
                                                          as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(scheduled.reload.sent_via_inbox_id).to eq(inbox_x.id)
    end

    it 'keeps the number on an edit that names none' do
      schedule(agent_xy, send_as_inbox_id: inbox_y.id)
      scheduled = ScheduledMessage.last

      patch "#{base}/scheduled_messages/#{scheduled.id}", params: { content: 'outro' }, headers: agent_xy.create_new_auth_token, as: :json
      expect(response).to have_http_status(:success)
      expect(scheduled.reload.sent_via_inbox_id).to eq(inbox_y.id)
    end

    it 'refuses an edit by someone without access to the number it leaves through' do
      schedule(agent_x)
      scheduled = ScheduledMessage.last
      agent_y = agent_of(inbox_y)

      patch "#{base}/scheduled_messages/#{scheduled.id}", params: { content: 'trocado' }, headers: agent_y.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(scheduled.reload.content).to eq('lembrete')
    end

    it 'refuses removing the attachment for someone without access to the number, keeping the file' do
      schedule(agent_x)
      scheduled = ScheduledMessage.last
      scheduled.attachment.attach(io: StringIO.new('conteúdo'), filename: 'nota.txt', content_type: 'text/plain')
      agent_y = agent_of(inbox_y)

      patch "#{base}/scheduled_messages/#{scheduled.id}", params: { remove_attachment: true }, headers: agent_y.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(scheduled.reload.attachment).to be_attached
    end

    # The author passes the editor check, and the edit is then refused because the number it leaves
    # through no longer sends. The file goes only with an edit that is saved.
    it 'keeps the file when the author\'s edit that removes it is refused' do
      schedule(agent_xy, send_as_inbox_id: inbox_y.id)
      scheduled = ScheduledMessage.last
      scheduled.attachment.attach(io: StringIO.new('conteúdo'), filename: 'nota.txt', content_type: 'text/plain')
      row_in(inbox_y).mark_group_left!

      patch "#{base}/scheduled_messages/#{scheduled.id}", params: { content: 'trocado', remove_attachment: true },
                                                          headers: agent_xy.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(scheduled.reload.attachment).to be_attached
      expect(scheduled.content).to eq('lembrete')
    end

    it 'takes an edit by someone else who also has the number' do
      schedule(agent_x)
      scheduled = ScheduledMessage.last

      patch "#{base}/scheduled_messages/#{scheduled.id}", params: { content: 'ajustado' }, headers: agent_xy.create_new_auth_token, as: :json
      expect(response).to have_http_status(:success)
      expect(scheduled.reload.content).to eq('ajustado')
    end
  end

  describe 'sending when due' do
    it 'leaves through the number stored, and only through it' do
      schedule(agent_xy, send_as_inbox_id: inbox_y.id)
      scheduled = perform_enqueued_jobs(except: WebhookJob) { run_due(ScheduledMessage.last) }

      expect(scheduled).to be_sent
      expect(scheduled.message.sent_via_inbox_id).to eq(inbox_y.id)
      expect(send_y).to have_been_requested.once
      expect(send_x).not_to have_been_requested
    end

    it 'fails with the reason when the number left the group in between' do
      schedule(agent_xy, send_as_inbox_id: inbox_y.id)
      row_in(inbox_y).mark_group_left!
      scheduled = run_due(ScheduledMessage.last)

      expect(scheduled).to be_failed
      expect(scheduled.failure_reason).to eq(I18n.t('errors.whatsapp.send_as_no_longer_allowed'))
      expect(scheduled.message).to be_nil
      expect(a_request(:post, /send-message/)).not_to have_been_made
    end

    it 'fails with the reason when the group was turned off in that inbox' do
      schedule(agent_xy, send_as_inbox_id: inbox_y.id)
      group_off_in(inbox_y)
      scheduled = run_due(ScheduledMessage.last)

      expect(scheduled).to be_failed
      expect(scheduled.failure_reason).to be_present
      expect(a_request(:post, /send-message/)).not_to have_been_made
    end

    it 'fails with the reason when the author lost access to the number' do
      schedule(agent_xy, send_as_inbox_id: inbox_y.id)
      agent_xy.inbox_members.find_by(inbox: inbox_y).destroy!
      scheduled = run_due(ScheduledMessage.last)

      expect(scheduled).to be_failed
      expect(scheduled.failure_reason).to be_present
      expect(a_request(:post, /send-message/)).not_to have_been_made
    end

    it 'shows the reason in the API' do
      schedule(agent_xy, send_as_inbox_id: inbox_y.id)
      row_in(inbox_y).mark_group_left!
      scheduled = run_due(ScheduledMessage.last)

      get "#{base}/scheduled_messages", headers: agent_xy.create_new_auth_token, as: :json
      listed = response.parsed_body['payload'].find { |row| row['id'] == scheduled.id }
      expect(listed).to include('status' => 'failed', 'failure_reason' => I18n.t('errors.whatsapp.send_as_no_longer_allowed'))
    end
  end

  describe 'a recurring series' do
    let(:rule) { { frequency: 'daily', interval: 1, end_type: 'never' } }

    def schedule_series(user, **extra)
      post "#{base}/recurring_scheduled_messages",
           params: { content: 'diário', status: 'active', recurrence_rule: rule, scheduled_at: 5.minutes.from_now.iso8601, **extra },
           headers: user.create_new_auth_token, as: :json
    end

    it 'stores the number and every occurrence copies it' do
      schedule_series(agent_xy, send_as_inbox_id: inbox_y.id)

      expect(response).to have_http_status(:success)
      series = RecurringScheduledMessage.last
      expect(series.sent_via_inbox_id).to eq(inbox_y.id)
      first = series.scheduled_messages.pending.sole
      expect(first.sent_via_inbox_id).to eq(inbox_y.id)

      run_due(first)
      expect(first).to be_sent
      expect(series.scheduled_messages.pending.sole.sent_via_inbox_id).to eq(inbox_y.id)
    end

    it 'is refused with two possible numbers and none picked' do
      expect { schedule_series(agent_xy) }.not_to change(RecurringScheduledMessage, :count)
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it 'refuses moving the next occurrence for someone without access to the number' do
      schedule_series(agent_x)
      series = RecurringScheduledMessage.last
      pending = series.scheduled_messages.pending.sole
      agent_y = agent_of(inbox_y)

      patch "#{base}/recurring_scheduled_messages/#{series.id}", params: { scheduled_at: 2.days.from_now.iso8601 },
                                                                 headers: agent_y.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(series.scheduled_messages.pending.sole).to eq(pending)
    end

    it 'refuses an edit of the series by someone without access to its number' do
      schedule_series(agent_x)
      series = RecurringScheduledMessage.last
      agent_y = agent_of(inbox_y)

      patch "#{base}/recurring_scheduled_messages/#{series.id}", params: { content: 'trocado' }, headers: agent_y.create_new_auth_token,
                                                                 as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(series.reload.content).to eq('diário')
    end

    it 'fails an occurrence whose number left, with the reason, and schedules the next one' do
      schedule_series(agent_xy, send_as_inbox_id: inbox_y.id)
      series = RecurringScheduledMessage.last
      row_in(inbox_y).mark_group_left!

      first = run_due(series.scheduled_messages.pending.sole)

      expect(first).to be_failed
      expect(first.failure_reason).to eq(I18n.t('errors.whatsapp.send_as_no_longer_allowed'))
      expect(series.scheduled_messages.pending.sole.sent_via_inbox_id).to eq(inbox_y.id)
      expect(a_request(:post, /send-message/)).not_to have_been_made
    end
  end

  it 'fails a due message with the reason when groups were switched off, and sends it nowhere' do
    schedule(agent_x)
    scheduled = ScheduledMessage.last

    with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') do
      perform_enqueued_jobs(except: [WebhookJob]) { run_due(scheduled) }
    end

    expect(scheduled).to be_failed
    expect(scheduled.failure_reason).to eq(I18n.t('errors.whatsapp.send_as_no_longer_allowed'))
    expect(group_conversation.messages.where(content: 'lembrete')).to be_empty
  end

  it 'an automation schedules nothing in a group' do
    actions = [{ action_name: 'create_scheduled_message', action_params: [{ content: 'x', delay_minutes: 5 }] }]
    rule = create(:automation_rule, account: account, actions: actions)
    expect { AutomationRules::ActionService.new(rule, account, group_conversation).perform }.not_to change(ScheduledMessage, :count)
  end
end
