require 'rails_helper'

RSpec.describe 'Scheduled Messages API', type: :request do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:scheduled_message) { create(:scheduled_message, account: account, inbox: inbox, conversation: conversation, author: agent) }

  before do
    create(:inbox_member, inbox: inbox, user: agent)
  end

  def scheduled_messages_url
    api_v1_account_conversation_scheduled_messages_url(account_id: account.id, conversation_id: conversation.display_id)
  end

  def scheduled_message_url(scheduled_message)
    api_v1_account_conversation_scheduled_message_url(
      account_id: account.id,
      conversation_id: conversation.display_id,
      id: scheduled_message.id
    )
  end

  it 'returns unauthorized for unauthenticated users' do
    get scheduled_messages_url
    expect(response).to have_http_status(:unauthorized)
  end

  describe 'GET #index' do
    it 'returns all scheduled messages ordered by scheduled_at' do
      later = create(:scheduled_message, account: account, inbox: inbox, conversation: conversation, author: agent, scheduled_at: 5.minutes.from_now)
      earlier = create(:scheduled_message, account: account, inbox: inbox, conversation: conversation, author: agent,
                                           scheduled_at: 2.minutes.from_now)

      get scheduled_messages_url, headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body['payload'].pluck('id')).to eq([later.id, earlier.id])
    end

    # The edit form sends back the value it was given, so a missing one turns the option off.
    it 'says which messages wait for no reply from the customer' do
      [true, false].each { |hold| create(:scheduled_message, conversation: conversation, inbox: inbox, account: account, hold_on_reply: hold) }

      get scheduled_messages_url, headers: agent.create_new_auth_token, as: :json

      held_on_reply = response.parsed_body['payload'].to_h { |message| [message['id'], message['hold_on_reply']] }
      expect(held_on_reply).to eq(conversation.scheduled_messages.to_h { |message| [message.id, message.hold_on_reply] })
    end
  end

  describe 'POST #create' do
    it 'creates a pending scheduled message with future time' do
      freeze_time do
        scheduled_at = 2.minutes.from_now

        post scheduled_messages_url,
             params: { content: 'Hello', status: 'pending', scheduled_at: scheduled_at.iso8601 },
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:success)
        expect(conversation.scheduled_messages.last).to have_attributes(status: 'pending', author_id: agent.id)
      end
    end

    it 'creates a draft without scheduled_at' do
      post scheduled_messages_url,
           params: { content: 'Draft message', status: 'draft' },
           headers: agent.create_new_auth_token,
           as: :json

      expect(response).to have_http_status(:success)
      expect(conversation.scheduled_messages.last).to have_attributes(status: 'draft', scheduled_at: nil)
    end

    it 'rejects pending schedules not in the future' do
      freeze_time do
        post scheduled_messages_url,
             params: { content: 'Hello', status: 'pending', scheduled_at: Time.current.iso8601 },
             headers: agent.create_new_auth_token,
             as: :json

        expect(response).to have_http_status(:unprocessable_content)
      end
    end
  end

  describe 'PATCH #update' do
    it 'updates a draft to pending with a future schedule' do
      freeze_time do
        draft = create(:scheduled_message, account: account, inbox: inbox, conversation: conversation, author: agent, status: :draft,
                                           scheduled_at: nil)

        patch scheduled_message_url(draft),
              params: { status: 'pending', scheduled_at: 2.minutes.from_now.iso8601 },
              headers: agent.create_new_auth_token,
              as: :json

        expect(response).to have_http_status(:success)
        expect(draft.reload.status).to eq('pending')
      end
    end

    describe 'with remove_attachment' do
      let(:file) { ActiveStorage::Blob.create_and_upload!(io: StringIO.new('prices'), filename: 'prices.pdf', content_type: 'application/pdf') }

      before { scheduled_message.update!(content: 'Our prices', attachment: file.signed_id) }

      def remove_file(params = {})
        perform_enqueued_jobs(only: ActiveStorage::PurgeJob) do
          patch scheduled_message_url(scheduled_message),
                params: { remove_attachment: true }.merge(params), headers: agent.create_new_auth_token, as: :json
        end
      end

      it 'keeps the text and the file when nothing would be left' do
        remove_file(content: '')

        expect(response).to have_http_status(:unprocessable_content)
        expect(scheduled_message.reload.content).to eq('Our prices')
        expect(scheduled_message.attachment.download).to eq('prices')
      end

      it 'takes the file out, and out of the storage, when the text stays' do
        remove_file

        expect(response).to have_http_status(:success)
        expect(response.parsed_body).not_to have_key('attachment')
        expect(scheduled_message.reload.attachment).not_to be_attached
        expect(ActiveStorage::Blob.exists?(file.id)).to be(false)
      end
    end

    it 'takes the template out only when it is sent empty' do
      scheduled_message.update!(template_params: { name: 'prices' })
      results = [{ content: 'New text' }, { template_params: nil }].map do |params|
        patch scheduled_message_url(scheduled_message), params: params, headers: agent.create_new_auth_token, as: :json
        scheduled_message.reload.template_params
      end

      expect(results).to eq([{ 'name' => 'prices' }, {}])
    end

    it 'rejects updates for sent messages' do
      scheduled_message.update!(status: :sent)

      patch scheduled_message_url(scheduled_message),
            params: { content: 'Updated' },
            headers: agent.create_new_auth_token,
            as: :json

      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe 'DELETE #destroy' do
    it 'deletes pending scheduled messages' do
      delete scheduled_message_url(scheduled_message), headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:success)
      expect(ScheduledMessage.exists?(scheduled_message.id)).to be(false)
    end

    it 'deletes pending scheduled messages with attachments' do
      scheduled_message.attachment.attach(
        io: Rails.root.join('spec/assets/avatar.png').open,
        filename: 'avatar.png',
        content_type: 'image/png'
      )

      delete scheduled_message_url(scheduled_message), headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:success)
      expect(ScheduledMessage.exists?(scheduled_message.id)).to be(false)
    end

    it 'rejects delete for sent messages' do
      scheduled_message.update!(status: :sent)

      delete scheduled_message_url(scheduled_message), headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(ScheduledMessage.exists?(scheduled_message.id)).to be(true)
    end
  end
end
