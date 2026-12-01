require 'rails_helper'

RSpec.describe Whatsapp::Groups::ReindexJob do
  include_context 'with a group in two inboxes'

  let(:conversation) { thread_in(first_row) }
  let(:reindexed) { [] }

  before do
    allow(ChatwootApp).to receive(:advanced_search_allowed?).and_return(true)
    calls = reindexed
    # Searchkick defines `reindex` on Message only where advanced search is installed.
    Message.define_singleton_method(:reindex) { |**options| calls << [all.pluck(:conversation_id).uniq, options] }
  end

  after { Message.singleton_class.remove_method(:reindex) }

  it 'reindexes the moved conversations once they are in their new inbox' do
    create(:message, conversation: conversation, account: account, inbox: first_inbox)

    described_class.new.perform([conversation.id], first_inbox.id)

    expect(reindexed).to eq([[[conversation.id], { mode: :async }]])
  end

  it 'waits for a move that has not committed yet' do
    expect { described_class.new.perform([conversation.id], second_inbox.id) }.to raise_error(described_class::NotMovedYet)
    expect(reindexed).to be_empty
  end
end
