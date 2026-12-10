require 'rails_helper'

RSpec.describe Conversations::ViewerPresenceService do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:other_agent) { create(:user, account: account, role: :agent) }

  before do
    create(:inbox_member, user: agent, inbox: inbox)
    create(:inbox_member, user: other_agent, inbox: inbox)
  end

  describe '#open!' do
    it 'registers the agent and broadcasts the viewer list' do
      allow(Rails.configuration.dispatcher).to receive(:dispatch)

      described_class.new(conversation, agent).open!

      expect(Rails.configuration.dispatcher).to have_received(:dispatch).with(
        Events::Types::CONVERSATION_VIEWERS_CHANGED,
        kind_of(Time),
        hash_including(
          conversation: conversation,
          users: array_including(hash_including(id: agent.id, type: 'user'))
        )
      )
    end
  end

  describe '#close!' do
    it 'removes the agent from the viewer list' do
      service = described_class.new(conversation, agent)
      service.open!
      allow(Rails.configuration.dispatcher).to receive(:dispatch)

      service.close!

      expect(Rails.configuration.dispatcher).to have_received(:dispatch).with(
        Events::Types::CONVERSATION_VIEWERS_CHANGED,
        kind_of(Time),
        hash_including(users: [])
      )
    end
  end

  describe '#viewers' do
    it 'returns every agent still inside the TTL window' do
      described_class.new(conversation, agent).open!
      described_class.new(conversation, other_agent).open!

      users = described_class.new(conversation, agent).viewers

      expect(users.map { |u| u[:id] }).to contain_exactly(agent.id, other_agent.id)
    end

    it 'drops stale viewers past the TTL' do
      described_class.new(conversation, agent).open!
      key = format(Redis::Alfred::CONVERSATION_VIEWERS, id: conversation.id)
      Redis::Alfred.zadd(key, (Time.zone.now - described_class::VIEWER_TTL - 5.seconds).to_i, agent.id)

      users = described_class.new(conversation, other_agent).viewers

      expect(users).to eq([])
    end
  end

  describe '#heartbeat!' do
    it 'broadcasts when a stale peer was pruned' do
      described_class.new(conversation, agent).open!
      key = format(Redis::Alfred::CONVERSATION_VIEWERS, id: conversation.id)
      Redis::Alfred.zadd(key, (Time.zone.now - described_class::VIEWER_TTL - 5.seconds).to_i, other_agent.id)

      allow(Rails.configuration.dispatcher).to receive(:dispatch)
      described_class.new(conversation, agent).heartbeat!

      expect(Rails.configuration.dispatcher).to have_received(:dispatch).with(
        Events::Types::CONVERSATION_VIEWERS_CHANGED,
        kind_of(Time),
        hash_including(users: [hash_including(id: agent.id)])
      )
    end

    it 'does not broadcast when nobody was pruned' do
      described_class.new(conversation, agent).open!
      allow(Rails.configuration.dispatcher).to receive(:dispatch)

      described_class.new(conversation, agent).heartbeat!

      expect(Rails.configuration.dispatcher).not_to have_received(:dispatch)
    end
  end
end
