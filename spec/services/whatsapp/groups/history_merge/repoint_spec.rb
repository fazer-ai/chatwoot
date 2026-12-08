require 'rails_helper'

# The bulk repointing Whatsapp::Groups::HistoryMerge does (#1083): a conflict nobody decided about
# stops it, and a polymorphic column is touched only for the type named.
RSpec.describe Whatsapp::Groups::HistoryMerge::Repoint do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:agent) { create(:user, account: account, role: :administrator) }
  let(:from) { create(:conversation, account: account, inbox: inbox) }
  let(:to) { create(:conversation, account: account, inbox: inbox) }

  before do
    create(:conversation_participant, conversation: from, user: agent)
    create(:conversation_participant, conversation: to, user: agent)
  end

  it 'raises on a conflict in a table not named to drop it' do
    expect { described_class.remap('conversation_participants', 'conversation_id', { from.id => to.id }) }
      .to raise_error(ActiveRecord::RecordNotUnique)
    expect(ConversationParticipant.where(conversation_id: from.id).count).to eq(1)
  end

  it 'drops the old row on a conflict in a table named to drop it' do
    described_class.remap('conversation_participants', 'conversation_id', { from.id => to.id }, on_conflict: :drop)

    expect(ConversationParticipant.where(user_id: agent.id).pluck(:conversation_id)).to eq([to.id])
  end

  it 'touches only the rows of the polymorphic type named' do
    about_conversation = create(:notification, account: account, user: agent, primary_actor: from)
    about_other = create(:notification, account: account, user: agent, primary_actor: from)
    about_other.update_columns(primary_actor_type: 'Message') # rubocop:disable Rails/SkipsModelValidations

    described_class.remap('notifications', 'primary_actor_id', { from.id => to.id }, scope: "t.primary_actor_type = 'Conversation'")

    expect([about_conversation.reload.primary_actor_id, about_other.reload.primary_actor_id]).to eq([to.id, from.id])
  end
end
