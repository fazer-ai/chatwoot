require 'rails_helper'

# The file of a WhatsApp group message is stored on one replica's row (#1128) and belongs to all of them
# (#1188). Inbox X holds the files here, and the agent under test sees inbox Y only.
RSpec.describe 'WhatsApp group shared media', type: :request do
  let(:account) { create(:account) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent_y) { create(:user, account: account, role: :agent) }
  let(:group) { create(:contact, account: account, identifier: %w[120363000000000018 g.us].join('@'), group_type: :group, name: 'Equipe') }
  let(:inboxes) do
    %w[+5511900000021 +5511900000022].map do |phone|
      create(:channel_whatsapp, account: account, phone_number: phone, provider: 'baileys', validate_provider_config: false,
                                received_messages: false).inbox
    end
  end
  let!(:replicas) do
    inboxes.map do |inbox|
      row = ContactInbox.create!(inbox: inbox, contact: group, source_id: '120363000000000018', group_enabled: true)
      create(:conversation, account: account, inbox: inbox, contact: group, contact_inbox: row, group_type: :group)
    end
  end
  let(:replica_x) { replicas[0] }
  let(:replica_y) { replicas[1] }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before { create(:inbox_member, user: agent_y, inbox: inboxes[1]) }

  def message(conversation, source_id, **attributes)
    create(:message, account: account, inbox: conversation.inbox, conversation: conversation, message_type: :incoming, sender: group,
                     content: source_id, source_id: source_id, **attributes)
  end

  def attach(message, name = 'foto.png')
    Attachment.create!(message: message, account_id: account.id, file_type: :image,
                       file: { io: StringIO.new(name), filename: name, content_type: 'image/png' })
  end

  # A photo both inboxes received, stored on X's row.
  def shared_photo(source_id)
    rows = replicas.map { |replica| message(replica, source_id) }
    attach(rows[0])
    rows
  end

  # A photo the agent sent from X, whose echo reached Y.
  def sent_photo(source_id)
    sent = message(replica_x, nil, message_type: :outgoing, sender: admin, content: source_id)
    attach(sent)
    sent.update!(source_id: source_id)
    [sent, message(replica_y, source_id, content_attributes: { Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR => inboxes[0].id })]
  end

  def files_of(path, user, **params)
    get "/api/v1/accounts/#{account.id}/#{path}", params: params, headers: user.create_new_auth_token
    expect(response).to have_http_status(:success)
    response.parsed_body
  end

  def in_conversation(conversation, user, **) = files_of("conversations/#{conversation.display_id}/attachments", user, **)
  def in_contact(user, **) = files_of("contacts/#{group.id}/attachments", user, **)

  it "lists the files of the group in the conversation of an inbox that holds none, under its own messages' ids" do
    photo = shared_photo('PIC')
    sent = sent_photo('SENT')

    listed = in_conversation(replica_y, agent_y)

    expect(listed['payload'].pluck('message_id')).to eq([sent[1].id, photo[1].id])
    expect(listed['payload'].pluck('data_url')).to all(be_present)
    expect(listed['meta']['total_count']).to eq(2)
    expect(in_conversation(replica_x, admin)['payload'].pluck('message_id')).to eq([sent[0].id, photo[0].id])
  end

  it 'gives a person who sees one inbox nothing that leads to the other' do
    rows = [shared_photo('PIC'), sent_photo('SENT')]
    attach(message(replica_x, 'ONLY_X'))
    attach(message(replica_x, nil, private: true, message_type: :outgoing, sender: admin))

    from_contact = in_contact(agent_y)

    expect(from_contact['payload'].map { |file| file.values_at('message_id', 'conversation_id') })
      .to eq(rows.reverse.map { |row| [row[1].id, replica_y.display_id] })
    expect(from_contact['meta']['total_count']).to eq(2)
    expect(in_conversation(replica_y, agent_y)['payload'].size).to eq(2)

    listed = files_of("conversations/#{replica_y.display_id}/messages", agent_y)['payload'].flat_map { |row| row['attachments'].to_a }
    expect(listed.pluck('message_id')).to match_array(rows.map { |row| row[1].id })
    get "/api/v1/accounts/#{account.id}/conversations/#{replica_x.display_id}/attachments", headers: agent_y.create_new_auth_token
    expect(response).not_to have_http_status(:success)
  end

  it 'names the message of the replica in its events and webhooks' do
    shared_photo('PIC')
    row = replica_y.messages.find_by!(source_id: 'PIC')

    expect(row.push_event_data[:attachments].pluck(:message_id)).to eq([row.id])
    expect(row.webhook_data[:attachments].pluck(:message_id)).to eq([row.id])
  end

  it 'answers a change to the file with the message it was asked through, and announces it there' do
    row = shared_photo('PIC')[1].then { |stored| Message.find(stored.id) }
    base = "/api/v1/accounts/#{account.id}/conversations/#{replica_y.display_id}/messages/#{row.id}/attachments"
    before = row.updated_at
    card = replica_y.reload.updated_at

    patch "#{base}/#{row.attachments.sole.id}", params: { meta: { note: 'ok' } }, headers: agent_y.create_new_auth_token, as: :json

    expect(response.parsed_body['message_id']).to eq(row.id)
    expect(row.reload.updated_at).to be > before
    expect(replica_y.reload.updated_at).to eq(card)
  end

  it 'reads the files only: saving one would move it to the row it is shown with' do
    shared_photo('PIC')

    expect(replica_y.attachments.sole).to be_readonly
  end

  it 'lists each file once in the contact for a person who sees every inbox, with the row the consolidated view shows' do
    photo = shared_photo('PIC')
    sent = sent_photo('SENT')
    # Moved to replicas: the file stays on a row nobody opens, and the echo came first.
    system = create(:inbox, account: account, whatsapp_groups_system: true)
    hidden = create(:conversation, account: account, inbox: system, contact: group, group_type: :group)
    echo = message(replica_y, 'MOVED', content_attributes: { Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR => inboxes[0].id })
    moved = message(replica_x, 'MOVED', message_type: :outgoing, sender: nil)
    file = attach(moved)
    holder = Message.insert!({ account_id: account.id, inbox_id: system.id, conversation_id: hidden.id, message_type: 0, # rubocop:disable Rails/SkipsModelValidations
                               group_message_content_id: echo.group_message_content_id, created_at: Time.current, updated_at: Time.current })
                    .first['id']
    file.update_columns(message_id: holder) # rubocop:disable Rails/SkipsModelValidations
    echo.group_message_content.update!(attachments_message_id: holder)

    listed = in_contact(admin)

    expect(listed['payload'].map { |item| item.values_at('message_id', 'conversation_id') })
      .to eq([moved, sent[0], photo[0]].map { |row| [row.id, replica_x.display_id] })
    expect(listed['meta']['total_count']).to eq(3)
    expect(in_contact(agent_y)['payload'].first['message_id']).to eq(echo.id)
  end

  it 'drops a file from the replica its message was deleted in, and from every one when the account deleted its own' do
    photo = shared_photo('PIC')
    sent = sent_photo('SENT')
    allow(Messages::DeleteOnChannelJob).to receive(:perform_later)
    [photo[0], sent[0]].each do |row|
      delete "/api/v1/accounts/#{account.id}/conversations/#{replica_x.display_id}/messages/#{row.id}", headers: admin.create_new_auth_token
      expect(response).to have_http_status(:success)
    end

    expect(in_conversation(replica_x, admin)).to eq('meta' => { 'total_count' => 0 }, 'payload' => [])
    expect(in_conversation(replica_y, agent_y)['payload'].pluck('message_id')).to eq([photo[1].id])
    expect(in_contact(admin)['payload'].pluck('message_id')).to eq([photo[1].id])
  end

  # What the dashboard asks for when a file of the media tab is opened in its conversation.
  it 'leads to the message in the conversation, consolidated or not' do
    photo = shared_photo('PIC')
    sent = sent_photo('SENT')
    message(replica_x, 'LAST')

    { agent_y => [replica_y, 1], admin => [replica_x, 0] }.each do |user, (conversation, index)|
      [photo, sent].each do |rows|
        page = files_of("conversations/#{conversation.display_id}/messages", user,
                        consolidated: true, after: rows[index].id, before: MessageFinder::MESSAGE_ID_MAX + 1)['payload']
        expect(page.first['id']).to eq(rows[index].id)
        expect(page.first['attachments'].pluck('message_id')).to eq([rows[index].id])
      end
    end
  end

  it 'lists the files of an ordinary conversation from the newest, as a group' do
    ordinary = create(:conversation, account: account)
    files = [2, 1].map { |hours| attach(create(:message, account: account, conversation: ordinary, created_at: hours.hours.ago)) }

    expect(in_conversation(ordinary, admin)['payload'].pluck('id')).to eq(files.reverse.map(&:id))
  end

  it 'counts and pages the files wherever each is stored' do
    stub_const('Api::V1::Accounts::ConversationsController::ATTACHMENT_RESULTS_PER_PAGE', 2)
    rows = %w[A B C].map.with_index do |source_id, index|
      pair = replicas.map { |replica| message(replica, source_id) }
      attach(pair[index % 2]).update_columns(created_at: index.minutes.from_now) # rubocop:disable Rails/SkipsModelValidations
      pair[1].id
    end

    pages = [1, 2, 3].map { |page| in_conversation(replica_y, agent_y, page: page) }

    expect(pages.map { |page| page['payload'].pluck('message_id') }).to eq([[rows[2], rows[1]], [rows[0]], []])
    expect(pages.map { |page| page['meta']['total_count'] }).to all(eq(3))
  end
end
