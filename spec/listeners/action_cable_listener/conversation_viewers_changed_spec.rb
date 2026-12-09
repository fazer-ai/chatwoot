require 'rails_helper'

describe ActionCableListener do
  let(:listener) { described_class.instance }
  let!(:account) { create(:account) }
  let!(:admin) { create(:user, account: account, role: :administrator) }
  let!(:inbox) { create(:inbox, account: account) }
  let!(:agent) { create(:user, account: account, role: :agent) }
  let!(:conversation) { create(:conversation, account: account, inbox: inbox) }
  let(:users) { [agent.push_event_data] }

  before do
    create(:inbox_member, user: agent, inbox: inbox)
  end

  describe '#conversation_viewers_changed' do
    let(:event) do
      Events::Base.new(
        :'conversation.viewers_changed',
        Time.zone.now,
        conversation: conversation,
        users: users
      )
    end

    it 'broadcasts the viewer list to inbox agents and admins, not the contact' do
      expect(conversation.inbox.reload.inbox_members.count).to eq(1)
      expect(ActionCableBroadcastJob).to receive(:perform_now).with(
        a_collection_containing_exactly(admin.pubsub_token, agent.pubsub_token),
        'conversation.viewers_changed',
        hash_including(
          conversation: conversation.contact_push_event_data,
          users: users,
          account_id: account.id
        )
      )

      listener.conversation_viewers_changed(event)
    end
  end
end
