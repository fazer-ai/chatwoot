require 'rails_helper'

RSpec.describe MessageGroupContent do
  let(:account) { create(:account) }
  let(:conversation) { create(:conversation, account: account) }
  let(:group_contact) { create(:contact, account: account, group_type: :group) }

  def message(content)
    create(:message, account: account, conversation: conversation, content: content)
  end

  def replicas(content, count = 1, owner: account)
    record = GroupMessageContent.create!(account_id: owner.id, group_contact_id: group_contact.id, source_id: SecureRandom.hex, content: content)
    Array.new(count) do
      message('own').tap { |row| row.update_columns(group_message_content_id: record.id, content: nil) } # rubocop:disable Rails/SkipsModelValidations
    end
  end

  def search(term, operator: 'ILIKE :search')
    Message.where(Message.content_search_sql(operator, account_id: account.id, search: term))
  end

  describe '.content_search_sql' do
    it 'finds the rows with their own text and every replica of a matching shared one' do
      own = message('Nota fiscal 10')
      shared = replicas('segue a NOTA FISCAL', 2)
      message('bom dia')
      replicas('bom dia')
      message('vazia').update_columns(content: nil) # rubocop:disable Rails/SkipsModelValidations

      expect(search('%nota fiscal%')).to contain_exactly(own, *shared)
      expect(search('nota <-> fiscal', operator: '@@ to_tsquery(:search)')).to contain_exactly(own, *shared)
    end

    it 'finds the same rows when more shared contents match than it lists by id' do
      stub_const('MessageGroupContent::SHARED_MATCHES_LISTED', 1)
      own = message('nota fiscal')
      shared = replicas('nota fiscal 1') + replicas('nota fiscal 2') + replicas('nota fiscal 3')

      expect(search('%nota fiscal%')).to contain_exactly(own, *shared)
    end

    it "leaves another account's shared contents out" do
      replicas('nota fiscal', owner: create(:account))

      expect(search('%nota fiscal%')).to be_empty
    end

    it 'reads a term as text, whatever it looks like' do
      own = message("50% d'água ? :search")
      shared = replicas("50% d'água ? :search")

      expect(search("%50% d'água ? :search%")).to contain_exactly(own, *shared)
    end

    # Only bitmap scans are left, and one needs an index that serves the predicate. A plain index scan can
    # also walk the whole table in the index's order, which Postgres prefers on a small one.
    describe 'the index it can use' do
      def plan(term)
        %w[seqscan indexscan indexonlyscan].each { |scan| Message.connection.execute("SET LOCAL enable_#{scan} = off") }
        Message.connection.select_values("EXPLAIN #{search(term).to_sql}").join("\n")
      end

      it 'is the text index when no shared content matches' do
        expect(plan('%zqxjkv%')).to include('index_messages_on_content')
      end

      it 'is the text index and the shared content index when a few match' do
        replicas('zqxjkv')

        expect(plan('%zqxjkv%')).to include('index_messages_on_content', 'index_messages_on_group_message_content_id')
      end
    end
  end
end
