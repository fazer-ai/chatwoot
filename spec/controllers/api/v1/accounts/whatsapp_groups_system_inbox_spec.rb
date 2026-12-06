require 'rails_helper'

# The API around a WhatsApp group's conversation once it is kept in the account's hidden system
# inbox (#1050): the inbox itself is out of every endpoint but reports, the conversation is reached
# through the real inboxes the group is on in, and every outgoing action names a number the person
# acting has access to.
describe 'WhatsApp groups system inbox API', type: :request do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent_x) { agent_of(inbox_x) }
  let(:agent_y) { agent_of(inbox_y) }
  let(:agent_z) { agent_of(create(:inbox, account: account)) }
  let(:json) { { 'Content-Type' => 'application/json' } }
  let(:base) { "/api/v1/accounts/#{account.id}" }
  let(:conversation_path) { "#{base}/conversations/#{group_conversation.display_id}" }

  before do
    group_on_in(inbox_x, inbox_y)
    stub_request(:post, %r{\.baileys\.test/connections/\+?\d+/send-message})
      .to_return(status: 200, body: { data: { key: { id: 'WA-1' } } }.to_json, headers: json)
  end

  def outgoing_by(user, via:)
    Current.user = user
    create(:message, conversation: group_conversation, inbox: system_inbox, account: account, message_type: :outgoing,
                     content: 'resposta', sender: user, sent_via_inbox_id: via.id, source_id: "WA-#{SecureRandom.hex(4)}")
  ensure
    Current.reset
  end

  describe 'the system inbox is out of the inbox endpoints' do
    it '[C1] [M2] is not listed, unless an administrator asks for it for reports, marked' do
      get "#{base}/inboxes", headers: admin.create_new_auth_token, as: :json
      expect(response.parsed_body['payload'].pluck('id')).not_to include(system_inbox.id)

      get "#{base}/inboxes", params: { include_system: true }, headers: admin.create_new_auth_token
      listed = response.parsed_body['payload'].find { |inbox| inbox['id'] == system_inbox.id }
      expect(listed['whatsapp_groups_system']).to be(true)

      get "#{base}/inboxes", params: { include_system: true }, headers: agent_x.create_new_auth_token
      expect(response.parsed_body['payload'].pluck('id')).not_to include(system_inbox.id)
    end

    it '[C2] cannot be read, changed or deleted, even by an administrator' do
      get "#{base}/inboxes/#{system_inbox.id}", headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:not_found)
      patch "#{base}/inboxes/#{system_inbox.id}", params: { name: 'x' }, headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:not_found)
      delete "#{base}/inboxes/#{system_inbox.id}", headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:not_found)
      expect(system_inbox.reload).to be_present
    end

    it '[C15] takes no members' do
      post "#{base}/inbox_members", params: { inbox_id: system_inbox.id, user_ids: [agent_x.id] }, headers: admin.create_new_auth_token,
                                    as: :json
      expect(response).to have_http_status(:not_found)
      expect(system_inbox.inbox_members).to be_empty
    end

    it '[C7] has no Groups tab' do
      get "#{base}/inboxes/#{system_inbox.id}/whatsapp_groups", headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:not_found)
    end

    it '[C9] [C10] takes no conversation and no contact inbox' do
      contact = create(:contact, account: account)
      post "#{base}/conversations", params: { inbox_id: system_inbox.id, contact_id: contact.id }, headers: admin.create_new_auth_token,
                                    as: :json
      expect(response).to have_http_status(:not_found)
      post "#{base}/contacts/#{contact.id}/contact_inboxes", params: { inbox_id: system_inbox.id }, headers: admin.create_new_auth_token,
                                                             as: :json
      expect(response).to have_http_status(:not_found)
    end

    it '[C5] is never a contactable inbox, and [C6] never one of the inboxes the group is in' do
      get "#{base}/contacts/#{group_contact.id}/contactable_inboxes", headers: admin.create_new_auth_token, as: :json
      expect(response.parsed_body['payload'].map { |row| row.dig('inbox', 'id') }).not_to include(system_inbox.id)

      get "#{base}/contacts/#{group_contact.id}/group_inboxes", headers: admin.create_new_auth_token, as: :json
      expect(response.parsed_body['payload'].pluck('inbox_id')).to contain_exactly(inbox_x.id, inbox_y.id)
    end

    it '[A35] [A36] is never the number a group command runs as' do
      get "#{base}/contacts/#{group_contact.id}/group_members", params: { inbox_id: system_inbox.id }, headers: admin.create_new_auth_token,
                                                                as: :json
      expect(response).to have_http_status(:not_found)
    end

    it '[C8] cannot create a group' do
      expect do
        post "#{base}/groups", params: { inbox_id: system_inbox.id, subject: 'Novo', participants: ['+5511911112222'] },
                               headers: admin.create_new_auth_token, as: :json
      end.not_to change(Contact, :count)
      expect(response).to have_http_status(:not_found).or have_http_status(:forbidden)
    end
  end

  describe 'who reaches the conversation' do
    it '[B7] opens for an agent of an inbox the group is on in, and not for anyone else' do
      get conversation_path, headers: agent_y.create_new_auth_token, as: :json
      expect(response).to have_http_status(:ok)

      get conversation_path, headers: agent_z.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unauthorized).or have_http_status(:not_found)
    end

    it '[B3] lists for assignment the agents of the inboxes it is seen through, and administrators' do
      agent_x
      agent_z
      admin
      get "#{base}/assignable_agents", params: { inbox_ids: [system_inbox.id], conversation_id: group_conversation.display_id },
                                       headers: agent_y.create_new_auth_token
      ids = response.parsed_body['payload'].pluck('id')
      expect(ids).to include(agent_x.id, agent_y.id, admin.id)
      expect(ids).not_to include(agent_z.id)
    end

    it '[B3] takes as participant an agent of an inbox it is seen through, and refuses one of none' do
      post "#{conversation_path}/participants", params: { user_ids: [agent_y.id] }, headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:ok)

      post "#{conversation_path}/participants", params: { user_ids: [agent_z.id] }, headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it '[B8] lets an agent who sees it schedule a message, and nobody else' do
      params = { content: 'depois', scheduled_at: 1.day.from_now.iso8601 }
      post "#{conversation_path}/scheduled_messages", params: params, headers: agent_x.create_new_auth_token, as: :json
      expect(response).to have_http_status(:ok)

      post "#{conversation_path}/scheduled_messages", params: params, headers: agent_z.create_new_auth_token, as: :json
      expect(response).not_to have_http_status(:ok)
    end
  end

  describe 'every outgoing action names a number the person has' do
    it '[M5] sends through the agent single number with no pick, and refuses a number they lack' do
      post "#{conversation_path}/messages", params: { content: 'oi' }, headers: agent_x.create_new_auth_token, as: :json
      expect(response).to have_http_status(:ok)
      expect(group_conversation.messages.last.sent_via_inbox_id).to eq(inbox_x.id)

      post "#{conversation_path}/messages/send_as", params: { content: 'oi', send_as_inbox_id: inbox_y.id },
                                                    headers: agent_x.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it '[M5] refuses an administrator who names no number, since there is no default' do
      post "#{conversation_path}/messages", params: { content: 'oi' }, headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it '[A13] refuses an incoming message created through the API' do
      post "#{conversation_path}/messages", params: { content: 'falso', message_type: 'incoming' }, headers: admin.create_new_auth_token,
                                            as: :json
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it '[A22] refuses an edit by someone without access to the number that sent it, with no provider call' do
      message = outgoing_by(agent_y, via: inbox_y)
      edit = stub_request(:any, /edit/)

      patch "#{conversation_path}/messages/#{message.id}/edit_content", params: { content: 'mudou' }, headers: agent_x.create_new_auth_token,
                                                                        as: :json

      expect(response).not_to have_http_status(:ok)
      expect(message.reload.content).to eq('resposta')
      expect(edit).not_to have_been_made
    end

    it '[A24] refuses a revoke by someone without access to the number that sent it' do
      message = outgoing_by(agent_y, via: inbox_y)

      delete "#{conversation_path}/messages/#{message.id}/send_as", headers: agent_x.create_new_auth_token, as: :json

      expect(response).not_to have_http_status(:ok)
      expect(message.reload.content).to eq('resposta')
    end

    it '[A25] refuses a retry by someone without access to the number, enqueuing nothing' do
      message = outgoing_by(agent_y, via: inbox_y)
      message.update_columns(status: Message.statuses[:failed]) # rubocop:disable Rails/SkipsModelValidations

      expect do
        post "#{conversation_path}/messages/#{message.id}/retry_send_as", headers: agent_x.create_new_auth_token, as: :json
      end.not_to have_enqueued_job(Whatsapp::Groups::SendAsReplyJob)
      expect(message.reload).to be_failed
    end

    it '[A28] refuses a status update through the API' do
      message = outgoing_by(agent_x, via: inbox_x)
      patch "#{conversation_path}/messages/#{message.id}", params: { status: 'read' }, headers: admin.create_new_auth_token, as: :json
      expect(response).not_to have_http_status(:ok)
    end

    it '[A29] [A31] reacts through the picked number, and refuses one the agent lacks' do
      target = group_conversation.messages.incoming.where.not(source_id: nil).first

      post "#{conversation_path}/messages/#{target.id}/reactions", params: { emoji: '👍', send_as_inbox_id: inbox_x.id },
                                                                   headers: agent_x.create_new_auth_token, as: :json
      expect(response).to have_http_status(:ok)
      expect(group_conversation.messages.reorder(:id).last.sent_via_inbox_id).to eq(inbox_x.id)

      post "#{conversation_path}/messages/#{target.id}/reactions", params: { emoji: '🎉', send_as_inbox_id: inbox_y.id },
                                                                   headers: agent_x.create_new_auth_token, as: :json
      expect(response).not_to have_http_status(:ok)
    end

    it '[A26] [A34] refuses history and history media for a group' do
      post "#{conversation_path}/sync_history", headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      post "#{conversation_path}/fetch_history_media", headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe 'starting a conversation for a group' do
    it '[B16] [M5] lands in the one conversation kept in the system inbox, sent through the inbox named' do
      expect do
        post "#{base}/conversations", params: { inbox_id: inbox_y.id, contact_id: group_contact.id, source_id: group_source_id,
                                                message: { content: 'abrindo' } },
                                      headers: agent_y.create_new_auth_token, as: :json
      end.not_to change(Conversation, :count)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['id']).to eq(group_conversation.display_id)
      expect(group_conversation.messages.reorder(:id).last.sent_via_inbox_id).to eq(inbox_y.id)
    end

    it '[M5] refuses through an inbox the group is off in' do
      group_off_in(inbox_y)
      post "#{base}/conversations", params: { inbox_id: inbox_y.id, contact_id: group_contact.id, source_id: group_source_id },
                                    headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end
end
