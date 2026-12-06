require 'rails_helper'

# A WhatsApp group's one conversation, kept in the account's hidden system inbox, is seen through
# every real inbox the group is on in, and only through those: the system inbox has no members, so
# a group off everywhere is seen by administrators only. Each surface that lists, opens, searches,
# counts or pushes a conversation is asked here, for an agent of an inbox the group is on in and
# for one with no such inbox.
describe GroupAudience, type: :request do
  let(:account) { create(:account) }
  let(:inbox_x) { baileys_inbox('X') }
  let(:inbox_y) { baileys_inbox('Y') }
  let(:inbox_z) { baileys_inbox('Z') }
  let(:agent_x) { create(:user, account: account, role: :agent) }
  let(:agent_y) { create(:user, account: account, role: :agent) }
  let(:agent_z) { create(:user, account: account, role: :agent) }
  let(:group) { create(:contact, account: account, group_type: :group, name: 'Grupo Secreto', identifier: '120363000000000077@g.us') }
  let!(:row_x) { create(:contact_inbox, inbox: inbox_x, contact: group, source_id: '120363000000000077', group_enabled: true) }
  let!(:row_y) { create(:contact_inbox, inbox: inbox_y, contact: group, source_id: '120363000000000077', group_enabled: true) }
  let!(:conversation) do
    create(:conversation, account: account, inbox: system_row.inbox, contact: group, contact_inbox: system_row, group_type: :group)
  end

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    create(:inbox_member, inbox: inbox_x, user: agent_x)
    create(:inbox_member, inbox: inbox_y, user: agent_y)
    create(:inbox_member, inbox: inbox_z, user: agent_z)
    # Z is in the group too, with the group off there.
    create(:contact_inbox, inbox: inbox_z, contact: group, source_id: '120363000000000077', group_enabled: false)
    create(:message, account: account, inbox: conversation.inbox, conversation: conversation, message_type: :incoming,
                     content: 'palavra-chave sigilosa')
    Current.account = account
  end

  after { Current.reset }

  def baileys_inbox(name)
    channel = create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false)
    channel.inbox.tap { |inbox| inbox.update!(name: name) }
  end

  def system_row = Whatsapp::Groups::SystemInbox.row_for!(group)
  def admin = @admin ||= create(:user, account: account, role: :administrator)

  def finder(user, params = {})
    ConversationFinder.new(user, params.merge(status: 'open')).perform
  end

  describe 'Conversations::PermissionFilterService' do
    def visible(user, **)
      Conversations::PermissionFilterService.new(account.conversations, user, account, **).perform
    end

    it 'shows the group to agents of every inbox it is on in, and to no other agent' do
      expect(visible(agent_x)).to include(conversation)
      expect(visible(agent_y)).to include(conversation)
      expect(visible(agent_z)).not_to include(conversation)
    end

    it 'applies the same rule through the planner hint' do
      expect(visible(agent_y, plan_hint_selective_filter: true)).to include(conversation)
      expect(visible(agent_z, plan_hint_selective_filter: true)).not_to include(conversation)
    end

    it 'stops showing it through an inbox it is turned off in' do
      row_y.update!(group_enabled: false)

      expect(visible(agent_y)).not_to include(conversation)
      expect(visible(agent_x)).to include(conversation)
    end

    it 'shows it to administrators only when it is off everywhere' do
      row_y.update!(group_enabled: false)
      row_x.update!(group_enabled: false)

      expect(visible(agent_x)).not_to include(conversation)
      expect(visible(agent_y)).not_to include(conversation)
      expect(visible(admin)).to include(conversation)
    end

    it 'stops showing it through an inbox whose number left the group, or whose provider takes no part in groups' do
      row_y.mark_group_left!
      inbox_x.channel.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations

      expect(visible(agent_y)).not_to include(conversation)
      expect(visible(agent_x)).not_to include(conversation)
    end

    it 'shows it to administrators only with groups switched off' do
      with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') do
        expect(visible(agent_x)).not_to include(conversation)
        expect(visible(agent_y)).not_to include(conversation)
        expect(visible(admin)).to include(conversation)
      end
    end

    it 'never shows an individual conversation of another inbox' do
      other = create(:conversation, account: account, inbox: inbox_x)

      expect(visible(agent_y)).not_to include(other)
    end
  end

  # A group contact can have an ordinary conversation too, in an inbox that is not WhatsApp's: it
  # is seen through that inbox only, and nothing done to the group moves it.
  describe 'an ordinary conversation of the group contact' do
    let(:api_inbox) { create(:inbox, account: account, name: 'API') }
    let(:api_row) { create(:contact_inbox, inbox: api_inbox, contact: group, source_id: 'api-thread-1') }
    let!(:ordinary) { create(:conversation, account: account, inbox: api_inbox, contact: group, contact_inbox: api_row) }

    before do
      create(:message, account: account, inbox: api_inbox, conversation: ordinary, message_type: :incoming, content: 'nota sigilosa da api')
    end

    def visible(user, **)
      Conversations::PermissionFilterService.new(account.conversations, user, account, **).perform
    end

    it 'is not seen through the inboxes the group is on in' do
      expect(visible(agent_y)).not_to include(ordinary)
      expect(visible(agent_y, plan_hint_selective_filter: true)).not_to include(ordinary)
      messages = SearchService.new(current_user: agent_y, current_account: account, params: { q: 'sigilosa' }, search_type: 'Message')
                              .perform[:messages]
      expect(messages.map(&:conversation_id)).not_to include(ordinary.id)
    end

    it 'stays in its inbox when the group is turned off' do
      Whatsapp::Groups::Disable.new(contact_inbox: row_x).perform

      expect(conversation.reload.inbox).to eq(system_row.inbox)
      expect(ordinary.reload.inbox).to eq(api_inbox)
      expect(ordinary.messages.pluck(:inbox_id).uniq).to eq([api_inbox.id])
    end
  end

  describe 'ConversationFinder' do
    it 'lists and counts the group for an agent of an inbox it is on in' do
      result = finder(agent_y)

      expect(result[:conversations]).to include(conversation)
      expect(result[:count][:all_count]).to eq(1)
    end

    it 'neither lists nor counts it for an agent with no such inbox' do
      result = finder(agent_z)

      expect(result[:conversations]).not_to include(conversation)
      expect(result[:count][:all_count]).to eq(0)
      expect(ConversationFinder.new(agent_z, { status: 'open' }).perform_meta_only[:count][:all_count]).to eq(0)
    end

    it 'lists it under the filter of an inbox it is on in, and not under any other' do
      expect(finder(agent_y, inbox_id: inbox_y.id)[:conversations]).to include(conversation)
      expect(finder(agent_z, inbox_id: inbox_z.id)[:conversations]).not_to include(conversation)
      expect(finder(agent_z, inbox_id: inbox_x.id)[:conversations]).not_to include(conversation)
    end

    it 'syncs it only for an agent who sees it' do
      expect(ConversationFinder.new(agent_y, {}).perform_sync([conversation.display_id])).to include(conversation)
      expect(ConversationFinder.new(agent_z, {}).perform_sync([conversation.display_id])).to be_empty
    end
  end

  describe 'Conversations::FilterService' do
    def filtered(user)
      params = { payload: [{ attribute_key: 'status', filter_operator: 'equal_to', values: ['open'], query_operator: nil }] }
      Conversations::FilterService.new(params.with_indifferent_access, user, account).perform
    end

    it 'filters the group in for an agent who sees it and out for one who does not' do
      expect(filtered(agent_y)[:conversations]).to include(conversation)
      expect(filtered(agent_z)[:conversations]).not_to include(conversation)
      expect(filtered(agent_z)[:count][:all_count]).to eq(0)
    end
  end

  describe 'SearchService' do
    def search(user, type)
      SearchService.new(current_user: user, current_account: account, params: { q: type == 'Message' ? 'sigilosa' : 'Secreto' },
                        search_type: type).perform
    end

    it 'finds the conversation and its messages for an agent who sees it' do
      expect(search(agent_y, 'Conversation')[:conversations]).to include(conversation)
      expect(search(agent_y, 'Message')[:messages].map(&:conversation_id)).to include(conversation.id)
    end

    it 'finds neither for an agent with no inbox it is on in' do
      expect(search(agent_z, 'Conversation')[:conversations]).not_to include(conversation)
      expect(search(agent_z, 'Message')[:messages].map(&:conversation_id)).not_to include(conversation.id)
    end

    it 'finds the messages under the filter of an inbox the group is on in, and not under another' do
      account.enable_features!('advanced_search')
      create(:inbox_member, inbox: inbox_z, user: agent_y)

      found = lambda do |inbox|
        SearchService.new(current_user: agent_y, current_account: account, params: { q: 'sigilosa', inbox_id: inbox.id },
                          search_type: 'Message').perform[:messages].map(&:conversation_id)
      end

      expect(found.call(inbox_y)).to include(conversation.id)
      expect(found.call(inbox_z)).not_to include(conversation.id)
    end

    # The index can still list an inbox the group was turned off in: a hit is checked against who
    # sees its conversation now.
    it 'drops an indexed hit whose conversation the agent no longer sees' do
      message = conversation.messages.find_by!(content: 'palavra-chave sigilosa')
      hits = lambda do |user|
        service = SearchService.new(current_user: user, current_account: account, params: { q: 'sigilosa' }, search_type: 'Message')
        allow(service).to receive_messages(should_run_advanced_search?: true, advanced_search: instance_double(Searchkick::Relation, load: [message]))
        service.perform[:messages]
      end

      expect(hits.call(agent_y)).to eq([message])
      row_y.update!(group_enabled: false)
      expect(hits.call(agent_y)).to be_empty
      expect(hits.call(agent_x)).to eq([message])
    end
  end

  # Against a real index: runs with OPENSEARCH_URL set (Enterprise's advanced search).
  describe 'advanced search', :opensearch, if: Message.respond_to?(:search) do
    let(:message) { conversation.messages.find_by!(content: 'palavra-chave sigilosa') }

    before do
      account.enable_features!('advanced_search')
      Message.reindex
    end

    def found_by(user, params = {})
      Message.search_index.refresh
      SearchService.new(current_user: user, current_account: account, params: { q: 'sigilosa' }.merge(params), search_type: 'Message')
                   .perform[:messages].map(&:id)
    end

    it 'indexes a group message with every inbox the group is on in, and an individual one with its own' do
      other = create(:message, account: account, inbox: inbox_x, conversation: create(:conversation, account: account, inbox: inbox_x))

      expect(message.search_data[:inbox_id]).to contain_exactly(conversation.inbox_id, inbox_x.id, inbox_y.id)
      expect(other.search_data[:inbox_id]).to eq([inbox_x.id])
    end

    it 'finds the group messages for an agent of an inbox the group is on in, and for no other agent' do
      expect(found_by(agent_y)).to include(message.id)
      expect(found_by(agent_z)).not_to include(message.id)
    end

    it 'finds them under the filter of an inbox the group is on in, and not under another' do
      create(:inbox_member, inbox: inbox_z, user: agent_y)

      expect(found_by(agent_y, inbox_id: inbox_y.id)).to include(message.id)
      expect(found_by(agent_y, inbox_id: inbox_z.id)).not_to include(message.id)
    end

    it 'indexes the messages again when the group is turned off or on in an inbox' do
      perform_enqueued_jobs { Whatsapp::Groups::Disable.new(contact_inbox: row_y).perform }
      expect(found_by(agent_y)).not_to include(message.id)

      row_z = ContactInbox.find_by!(inbox: inbox_z, contact: group)
      perform_enqueued_jobs { Whatsapp::Groups::Enable.new(contact_inbox: row_z).perform }
      expect(found_by(agent_z)).to include(message.id)
    end
  end

  describe 'opening it by id' do
    def open_as(user)
      get "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}", headers: user.create_new_auth_token, as: :json
      response
    end

    it 'opens for an agent of an inbox it is on in' do
      expect(open_as(agent_y)).to have_http_status(:ok)
    end

    it 'refuses an agent with no inbox it is on in, and its messages too' do
      expect(open_as(agent_z)).to have_http_status(:unauthorized)

      get "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/messages", headers: agent_z.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unauthorized)
    end

    it 'lists it in the REST index only for the agent who sees it' do
      get "/api/v1/accounts/#{account.id}/conversations", headers: agent_y.create_new_auth_token, as: :json
      expect(response.parsed_body.dig('data', 'payload').pluck('id')).to include(conversation.display_id)

      get "/api/v1/accounts/#{account.id}/conversations", headers: agent_z.create_new_auth_token, as: :json
      expect(response.parsed_body.dig('data', 'payload').pluck('id')).not_to include(conversation.display_id)
    end
  end

  describe 'real time and notifications' do
    def broadcast_tokens
      tokens = []
      allow(ActionCableBroadcastJob).to receive(:perform_later) { |members, *| tokens.concat(members) }
      yield
      tokens
    end

    it 'pushes its events to the agents who see it and to no other' do
      message = conversation.messages.find_by!(content: 'palavra-chave sigilosa')

      tokens = broadcast_tokens do
        ActionCableListener.instance.message_created(Events::Base.new('message.created', Time.zone.now, message: message))
        ActionCableListener.instance.conversation_updated(Events::Base.new('conversation.updated', Time.zone.now, conversation: conversation))
      end

      expect(tokens).to include(agent_x.pubsub_token, agent_y.pubsub_token)
      expect(tokens).not_to include(agent_z.pubsub_token)
    end

    # A custom role narrows what an agent sees, also through another inbox the group is on in.
    it 'leaves out an agent whose custom role does not let them see it', if: defined?(CustomRole) do
      conversation.update!(assignee: agent_x)
      role = create(:custom_role, account: account, permissions: ['conversation_participating_manage'])
      AccountUser.find_by!(account: account, user: agent_y).update!(custom_role: role)
      message = conversation.messages.find_by!(content: 'palavra-chave sigilosa')

      tokens = broadcast_tokens do
        ActionCableListener.instance.message_created(Events::Base.new('message.created', Time.zone.now, message: message))
      end

      expect(tokens).to include(agent_x.pubsub_token)
      expect(tokens).not_to include(agent_y.pubsub_token)
    end

    it 'refreshes unread counts for the agents who see it and for no other' do
      event = Events::Base.new('conversation.unread_count_changed', Time.zone.now, conversation: conversation)
      _account, members = Conversations::UnreadCounts::BroadcastScope.new(event).perform

      expect(members).to include(agent_x, agent_y)
      expect(members).not_to include(agent_z)
    end

    it 'notifies a new conversation to the agents who see it and to no other' do
      allow(NotificationBuilder).to receive(:new).and_call_original

      NotificationListener.instance.conversation_created(Events::Base.new('conversation.created', Time.zone.now, conversation: conversation))

      expect(NotificationBuilder).to have_received(:new).with(hash_including(user: agent_y, primary_actor: conversation))
      expect(NotificationBuilder).not_to have_received(:new).with(hash_including(user: agent_z))
    end

    it 'lists the notification with its conversation for an agent who sees the group through another inbox' do
      NotificationBuilder.new(notification_type: 'assigned_conversation_new_message', user: agent_y, account: account,
                              primary_actor: conversation).perform

      get "/api/v1/accounts/#{account.id}/notifications", headers: agent_y.create_new_auth_token, as: :json

      listed = response.parsed_body.dig('data', 'payload').find { |row| row['primary_actor_id'] == conversation.id }
      expect(listed['primary_actor']).to include('id' => conversation.display_id)
      expect(NotificationFinder.new(agent_z, account).accessible_conversation_ids([conversation.id])).to be_empty
    end

    it 'lets a notification reach an agent who sees it and no other' do
      [agent_y, agent_z].each do |agent|
        NotificationBuilder.new(notification_type: 'conversation_mention', user: agent, account: account, primary_actor: conversation).perform
      end

      expect(Notification.where(primary_actor: conversation).pluck(:user_id)).to eq([agent_y.id])
    end

    it 'takes the agents who see it as mentionable, and no other' do
      content = "[@y](mention://user/#{agent_y.id}/y) [@z](mention://user/#{agent_z.id}/z)"
      message = build(:message, account: account, inbox: conversation.inbox, conversation: conversation, message_type: :outgoing, private: true,
                                content: content, sender: agent_x)

      expect(Messages::MentionService.new(message: message).send(:filter_mentioned_ids_by_inbox)).to eq([agent_y.id.to_s])
    end
  end
end
