require 'rails_helper'

# Quotes and reactions picked in a WhatsApp group's consolidated view (#1135): the row shown can be
# another replica's, while what is written goes to one replica, which then points at its own row of
# the same group message. A private note stays in its replica.
RSpec.describe 'WhatsApp group consolidated view: quotes and reactions', type: :request do
  let(:account) { create(:account) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:group) { create(:contact, account: account, identifier: %w[120363000000000041 g.us].join('@'), group_type: :group, name: 'Obra') }
  let(:other_group) do
    create(:contact, account: account, identifier: %w[120363000000000042 g.us].join('@'), group_type: :group, name: 'Outra')
  end
  let(:inboxes) do
    %w[+5511900000041 +5511900000042 +5511900000043].map do |phone|
      create(:channel_whatsapp, account: account, phone_number: phone, provider: 'baileys', validate_provider_config: false,
                                received_messages: false).inbox
    end
  end
  let!(:replicas) { inboxes.map { |inbox| replica_of(group, inbox) } }
  let(:headers) { agent.create_new_auth_token }
  let(:base) { "/api/v1/accounts/#{account.id}/conversations" }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    account.update!(settings: { 'whatsapp_group_replicas' => true })
    # The agent sees the first two inboxes, not the third.
    create(:inbox_member, user: agent, inbox: inboxes[0])
    create(:inbox_member, user: agent, inbox: inboxes[1])
  end

  def replica_of(contact, inbox)
    row = ContactInbox.create!(inbox: inbox, contact: contact, source_id: contact.identifier.split('@').first, group_enabled: true)
    create(:conversation, account: account, inbox: inbox, contact: contact, contact_inbox: row, group_type: :group)
  end

  # One row per replica of the same group message, all pointing at its shared content.
  def group_message(source_id, replicas_in: replicas, contact: group)
    replicas_in.map do |replica|
      create(:message, account: account, inbox: replica.inbox, conversation: replica, message_type: :incoming,
                       content: "texto #{source_id}", source_id: source_id, sender: contact)
    end
  end

  def note(replica, content)
    create(:message, account: account, inbox: replica.inbox, conversation: replica, message_type: :outgoing, private: true,
                     content: content, sender: agent)
  end

  def react(replica, message, emoji = '👍')
    post "#{base}/#{replica.display_id}/messages/#{message.id}/reactions", params: { emoji: emoji }, headers: headers, as: :json
  end

  def reactions_in(replica)
    replica.messages.reload.select(&:reaction?)
  end

  describe 'a reaction' do
    it "to a row shown from another replica targets this replica's own row of the same message" do
      row_a, row_b, = group_message('M1')

      react(replicas[0], row_b)

      expect(response).to have_http_status(:ok)
      reaction = reactions_in(replicas[0]).sole
      expect(reaction.content_attributes['in_reply_to']).to eq(row_a.id)
      expect(reaction.content_attributes['in_reply_to_external_id']).to eq('M1')
      expect(reactions_in(replicas[1])).to be_empty
    end

    it 'toggles the same reaction row when it is removed through the sibling row' do
      _row_a, row_b, = group_message('M1')
      react(replicas[0], row_b)
      reaction = reactions_in(replicas[0]).sole

      react(replicas[0], row_b, '')

      expect(response).to have_http_status(:ok)
      expect(reaction.reload.content).to eq('')
      expect(reactions_in(replicas[0]).size).to eq(1)
    end

    it 'goes through the replica it is posted to, the one picked under Send as' do
      row_a, row_b, = group_message('M1')

      react(replicas[1], row_a)

      expect(response).to have_http_status(:ok)
      expect(reactions_in(replicas[1]).sole.content_attributes['in_reply_to']).to eq(row_b.id)
      expect(reactions_in(replicas[0])).to be_empty
    end

    it "is not found for a sibling's private note, which is reacted to in its own replica" do
      note_b = note(replicas[1], 'nota B')

      react(replicas[0], note_b)
      expect(response).to have_http_status(:not_found)

      react(replicas[1], note_b)
      expect(response).to have_http_status(:ok)
      reaction = reactions_in(replicas[1]).sole
      expect(reaction).to be_private
      expect(reaction.content_attributes['in_reply_to']).to eq(note_b.id)
    end

    it "is not found for a row of another group, or a message this replica's group never got" do
      other_row = group_message('X1', replicas_in: [replica_of(other_group, inboxes[1])], contact: other_group).first
      only_b = group_message('M2', replicas_in: [replicas[1]]).first

      react(replicas[0], other_row)
      expect(response).to have_http_status(:not_found)
      react(replicas[0], only_b)
      expect(response).to have_http_status(:not_found)
      expect(reactions_in(replicas[0])).to be_empty
    end

    it 'is not posted to a replica of an inbox the person cannot see' do
      _row_a, _row_b, row_c = group_message('M1')

      react(replicas[2], row_c)

      expect(response).to have_http_status(:unauthorized)
      expect(reactions_in(replicas[2])).to be_empty
    end

    it 'keeps reacting to its own row in an ordinary conversation' do
      direct = create(:conversation, account: account, inbox: inboxes[0])
      message = create(:message, account: account, inbox: inboxes[0], conversation: direct, message_type: :incoming, source_id: 'D1')

      react(direct, message)

      expect(response).to have_http_status(:ok)
      expect(reactions_in(direct).sole.content_attributes['in_reply_to']).to eq(message.id)
    end
  end

  describe 'a reply sent from the dashboard' do
    def send_reply(text)
      post "#{base}/#{replicas[0].display_id}/messages", params: { content: text }, headers: headers, as: :json
      Message.find(response.parsed_body['id'])
    end

    def echo_of(source_id, text)
      create(:message, account: account, inbox: inboxes[1], conversation: replicas[1], message_type: :incoming, content: text,
                       source_id: source_id, sender: group, content_attributes: { Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR => inboxes[0].id })
    end

    def confirm(message, source_id)
      Whatsapp::Session::Outbound::SourceIdReservation.assign(message, { source_id: source_id })
    end

    def timeline(replica)
      get "#{base}/#{replica.display_id}/messages", params: { consolidated: true }, headers: headers, as: :json
      response.parsed_body['payload'].map { |message| message.slice('id', 'content') }
    end

    it 'is one row of the consolidated view, whichever of its confirmation and its echo comes first' do
      first = send_reply('confirmada **antes**')
      confirm(first, 'OUT1')
      echo_of('OUT1', 'confirmada *antes*')
      second = send_reply('confirmada **depois**')
      echo_of('OUT2', 'confirmada *depois*')
      confirm(second, 'OUT2')

      sent = [{ 'id' => first.id, 'content' => 'confirmada **antes**' }, { 'id' => second.id, 'content' => 'confirmada **depois**' }]
      expect(timeline(replicas[0])).to eq(sent)
      expect(timeline(replicas[1])).to eq(sent)
    end

    it 'stays one row, deleted, when a person deletes it' do
      sent = send_reply('preço errado')
      confirm(sent, 'OUT3')
      echo = echo_of('OUT3', 'preço errado')

      delete "#{base}/#{replicas[0].display_id}/messages/#{sent.id}", headers: headers, as: :json

      expect(response).to have_http_status(:ok)
      expect(echo.reload).to be_deleted
      expect(timeline(replicas[1])).to eq([{ 'id' => sent.id, 'content' => I18n.t('conversations.messages.deleted') }])
    end

    it "keeps the mark of the account's number on an echo a person deletes, so it never reads as a customer's" do
      echo = echo_of('OUT4', 'oi')

      delete "#{base}/#{replicas[1].display_id}/messages/#{echo.id}", headers: headers, as: :json

      expect(echo.reload).to be_deleted
      expect(echo).to be_account_echo
    end
  end

  describe 'a row the echo is not linked to, sent before replies joined the shared content (#1186)' do
    let!(:sent) do
      row = create(:message, account: account, inbox: inboxes[0], conversation: replicas[0], message_type: :outgoing, content: 'enviada')
      row.update_column(:source_id, 'OUT9') # rubocop:disable Rails/SkipsModelValidations
      row
    end
    let!(:echo) do
      create(:message, account: account, inbox: inboxes[1], conversation: replicas[1], message_type: :incoming, content: 'enviada',
                       source_id: 'OUT9', sender: group, content_attributes: { Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR => inboxes[0].id })
    end

    it 'is reacted to through another replica by the WhatsApp id within the group' do
      expect(sent.reload.group_message_content_id).to be_nil

      react(replicas[1], sent)

      expect(response).to have_http_status(:ok)
      expect(reactions_in(replicas[1]).sole.content_attributes['in_reply_to']).to eq(echo.id)
    end

    it "is found from the other replica's linked echo too" do
      react(replicas[0], echo)

      expect(response).to have_http_status(:ok)
      expect(reactions_in(replicas[0]).sole.content_attributes['in_reply_to']).to eq(sent.id)
    end

    it 'never matches the same WhatsApp id in another group' do
      other = replica_of(other_group, inboxes[1])
      stray = create(:message, account: account, inbox: inboxes[1], conversation: other, message_type: :incoming, content: 'x',
                               sender: other_group)
      stray.update_column(:source_id, 'OUT9') # rubocop:disable Rails/SkipsModelValidations

      react(other, sent)

      expect(response).to have_http_status(:not_found)
    end
  end

  describe 'the consolidated timeline' do
    it 'leaves out reactions to rows of messages outside the page' do
      _row_a, row_b, = group_message('M1')
      old_reaction = create(:message, account: account, inbox: inboxes[1], conversation: replicas[1], message_type: :outgoing,
                                      content: '👍', sender: agent, content_attributes: { is_reaction: true, in_reply_to: row_b.id })
      21.times { |i| group_message("NEW#{i}") }

      get "#{base}/#{replicas[0].display_id}/messages", params: { consolidated: true }, headers: headers, as: :json

      expect(response.parsed_body['payload'].pluck('id')).not_to include(old_reaction.id)
    end

    it "shows a reaction made through another replica's number on the row it shows" do
      row_a, row_b, = group_message('M1')
      reaction = create(:message, account: account, inbox: inboxes[1], conversation: replicas[1], message_type: :outgoing, content: '👍',
                                  sender: agent, content_attributes: { is_reaction: true, in_reply_to: row_b.id })

      get "#{base}/#{replicas[0].display_id}/messages", params: { consolidated: true }, headers: headers, as: :json

      payload = response.parsed_body['payload']
      expect(payload.pluck('id')).to include(row_a.id, reaction.id)
      expect(payload.find { |message| message['id'] == reaction.id }['content_attributes']['in_reply_to_external_id']).to eq('M1')
    end
  end

  describe 'a multi-contact share' do
    # Baileys writes one row per card of a contactsArrayMessage, all with the share's WhatsApp id, and
    # none of them shares content across replicas.
    let!(:cards_a) { Array.new(2) { |i| share_card(replicas[0], inboxes[0], i) } }

    before { Array.new(2) { |i| share_card(replicas[1], inboxes[1], i) } }

    def share_card(replica, inbox, index)
      row = create(:message, account: account, inbox: inbox, conversation: replica, message_type: :incoming, content: "card #{index}",
                             sender: group)
      row.update_columns(source_id: 'SHARE1', group_message_content_id: nil) # rubocop:disable Rails/SkipsModelValidations
      row
    end

    it 'is not matched by its WhatsApp id, which names every card' do
      react(replicas[1], cards_a[1])

      expect(response).to have_http_status(:not_found)
      expect(reactions_in(replicas[1])).to be_empty
    end
  end

  describe 'a quote' do
    def write_note(replica, in_reply_to:)
      post "#{base}/#{replica.display_id}/messages",
           params: { content: 'resposta', private: true, content_attributes: { in_reply_to: in_reply_to } },
           headers: headers, as: :json
    end

    it "of a row shown from another replica points at this replica's own row of the same message" do
      row_a, row_b, = group_message('M1')

      write_note(replicas[0], in_reply_to: row_b.id)

      expect(response).to have_http_status(:ok)
      written = replicas[0].messages.reload.find_by(content: 'resposta')
      expect(written.content_attributes['in_reply_to']).to eq(row_a.id)
      expect(written.content_attributes['in_reply_to_external_id']).to eq('M1')
    end

    it "of a sibling's private note is kept only in the note's own replica" do
      note_b = note(replicas[1], 'nota B')

      write_note(replicas[0], in_reply_to: note_b.id)
      expect(replicas[0].messages.reload.find_by(content: 'resposta').content_attributes['in_reply_to']).to be_nil

      write_note(replicas[1], in_reply_to: note_b.id)
      expect(replicas[1].messages.reload.find_by(content: 'resposta').content_attributes['in_reply_to']).to eq(note_b.id)
    end

    it 'is not written in the replica of an inbox the person cannot see' do
      note_c = note(replicas[2], 'nota C')

      write_note(replicas[2], in_reply_to: note_c.id)

      expect(response).to have_http_status(:unauthorized)
      expect(replicas[2].messages.reload.where(content: 'resposta')).to be_empty
    end
  end
end
