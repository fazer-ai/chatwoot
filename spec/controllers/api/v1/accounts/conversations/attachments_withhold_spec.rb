require 'rails_helper'

RSpec.describe 'Conversation Message Attachments withhold API', type: :request do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:conversation) { create(:conversation, inbox: inbox, account: account) }
  let(:message) { create(:message, conversation: conversation, account: account, inbox: inbox, message_type: :incoming) }
  let(:attachment) do
    attachment = message.attachments.new(account: account, file_type: :image)
    attachment.file.attach(io: Rails.root.join('spec/assets/avatar.png').open, filename: 'avatar.png', content_type: 'image/png')
    attachment.save!
    attachment
  end
  let(:admin) { create(:user, account: account, role: :administrator) }

  def withhold(headers, message_id: message.id, id: attachment.id)
    post withhold_api_v1_account_conversation_message_attachment_url(
      account_id: account.id, conversation_id: conversation.display_id, message_id: message_id, id: id
    ), headers: headers, as: :json
  end

  it 'withholds the file for an administrator and keeps the blob' do
    blob = attachment.file.blob

    withhold(admin.create_new_auth_token)

    expect(response).to have_http_status(:success)
    expect(response.parsed_body).to include('id' => attachment.id, 'withheld' => true, 'data_url' => '', 'meta' => {})
    expect(response.parsed_body['withholding']).to include('withheld_by_type' => 'User', 'withheld_by_id' => admin.id,
                                                           'original_blob_id' => blob.id, 'checksum' => blob.checksum,
                                                           'original_file_type' => 'image')
    expect(attachment.reload.file).not_to be_attached
    expect(blob.service.exist?(blob.key)).to be(true)
  end

  it 'sends the message update event once, not again on a repeated call' do
    allow(Rails.configuration.dispatcher).to receive(:dispatch)

    withhold(admin.create_new_auth_token)
    withhold(admin.create_new_auth_token)

    expect(response).to have_http_status(:success)
    expect(Rails.configuration.dispatcher).to have_received(:dispatch)
      .with(Events::Types::MESSAGE_UPDATED, anything, hash_including(message: message)).once
  end

  it 'marks the file withheld in the conversation media list, with no url' do
    withhold(admin.create_new_auth_token)

    get attachments_api_v1_account_conversation_url(account_id: account.id, id: conversation.display_id),
        headers: admin.create_new_auth_token, as: :json

    expect(response.parsed_body['payload']).to contain_exactly(
      include('id' => attachment.id, 'withheld' => true, 'data_url' => '', 'thumb_url' => '')
    )
  end

  it 'refuses an agent with access to the conversation' do
    agent = create(:user, account: account, role: :agent)
    create(:inbox_member, inbox: inbox, user: agent)

    withhold(agent.create_new_auth_token)

    expect(response).to have_http_status(:unauthorized)
    expect(attachment.reload.file).to be_attached
  end

  it 'answers 404 for an attachment of another message' do
    other = create(:message, conversation: conversation, account: account, inbox: inbox)

    withhold(admin.create_new_auth_token, message_id: other.id)

    expect(response).to have_http_status(:not_found)
    expect(attachment.reload.file).to be_attached
  end

  context 'with an agent bot token' do
    let(:bot) { create(:agent_bot, account: account) }

    it 'withholds when the bot serves the inbox' do
      create(:agent_bot_inbox, agent_bot: bot, inbox: inbox, account: account)

      withhold({ api_access_token: bot.access_token.token })

      expect(response).to have_http_status(:success)
      expect(attachment.reload.file).not_to be_attached
    end

    it 'refuses a bot that does not serve the conversation' do
      create(:agent_bot_inbox, agent_bot: bot, inbox: create(:inbox, account: account), account: account)

      withhold({ api_access_token: bot.access_token.token })

      expect(response).to have_http_status(:unauthorized)
      expect(attachment.reload.file).to be_attached
    end

    it 'refuses a bot that only assigned the conversation to itself' do
      create(:agent_bot_inbox, agent_bot: bot, inbox: create(:inbox, account: account), account: account)
      conversation.update_columns(assignee_agent_bot_id: bot.id, ai_assignee_type: 'AgentBot') # rubocop:disable Rails/SkipsModelValidations

      withhold({ api_access_token: bot.access_token.token })

      expect(response).to have_http_status(:unauthorized)
      expect(attachment.reload.file).to be_attached
    end
  end

  it 'answers a repeated call after the withholding record was destroyed' do
    withhold(admin.create_new_auth_token)
    attachment.reload.withholding.destroy!

    withhold(admin.create_new_auth_token)

    expect(response).to have_http_status(:success)
    expect(response.parsed_body).to include('withheld' => true)
    expect(response.parsed_body['withholding']).to include('withheld_at' => be_present)
    expect(response.parsed_body['withholding']).not_to have_key('withheld_by_id')
  end

  it 'stops serving the address handed out before the file was withheld' do
    old_url = attachment.file_url
    withhold(admin.create_new_auth_token)

    get old_url

    expect(response).to have_http_status(:not_found)
  end

  it 'keeps serving a file that was not withheld' do
    get attachment.file_url

    expect(response).to have_http_status(:redirect)
  end

  it 'refuses a request that resolved the blob just before the withholding committed' do
    old_url = attachment.file_url
    allow(ActiveStorage::Blob).to receive(:find_signed!).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs).tap { Attachment.find(attachment.id).withhold!(admin) }
    end

    get old_url

    expect(response).to have_http_status(:not_found)
  end

  it 'refuses an old thumbnail address before any variant is processed' do
    thumb_url = attachment.thumb_url
    withhold(admin.create_new_auth_token)
    expect_any_instance_of(ActiveStorage::Blob).not_to receive(:open) # rubocop:disable RSpec/AnyInstance

    get thumb_url

    expect(response).to have_http_status(:not_found)
  end

  it 'refuses an outgoing file' do
    outgoing = create(:message, conversation: conversation, account: account, inbox: inbox, message_type: :outgoing)
    file = outgoing.attachments.new(account: account, file_type: :image)
    file.file.attach(io: Rails.root.join('spec/assets/avatar.png').open, filename: 'avatar.png', content_type: 'image/png')
    file.save!

    withhold(admin.create_new_auth_token, message_id: outgoing.id, id: file.id)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(file.reload.file).to be_attached
  end

  it 'refuses what carries no file' do
    location = message.attachments.create!(account: account, file_type: :location, coordinates_lat: 1, coordinates_long: 2)

    withhold(admin.create_new_auth_token, id: location.id)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(location.reload).not_to be_withheld
  end

  it 'withholds a provider type that holds a file of its own' do
    story = message.attachments.new(account: account, file_type: :ig_story)
    story.file.attach(io: Rails.root.join('spec/assets/avatar.png').open, filename: 'story.png', content_type: 'image/png')
    story.save!

    withhold(admin.create_new_auth_token, id: story.id)

    expect(response).to have_http_status(:success)
    expect(story.reload).to be_withheld
  end

  it 'answers a meta write that loaded the file before a withholding committed with the withheld row' do
    withheld_meanwhile = false
    allow_any_instance_of(Attachment).to receive(:update!).and_wrap_original do |original, *args| # rubocop:disable RSpec/AnyInstance
      unless withheld_meanwhile
        withheld_meanwhile = true
        fresh = Attachment.find(original.receiver.id)
        fresh.withhold!(admin)
      end
      original.call(*args)
    end

    patch api_v1_account_conversation_message_attachment_url(
      account_id: account.id, conversation_id: conversation.display_id, message_id: message.id, id: attachment.id
    ), params: { meta: { transcribed_text: 'late' } }, headers: admin.create_new_auth_token, as: :json

    expect(response).to have_http_status(:success)
    expect(response.parsed_body).to include('withheld' => true, 'meta' => {}, 'data_url' => '')
    expect(attachment.reload.meta).not_to have_key('transcribed_text')
  end
end
