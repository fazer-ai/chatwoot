require 'rails_helper'

RSpec.describe Whatsapp::Groups::ReplicaMaterialize do
  let(:account) { create(:account) }
  let(:group_contact) { create(:contact, account: account, group_type: :group) }
  let(:conversations) { create_list(:conversation, 2, account: account, contact: group_contact) }
  let(:record) do
    GroupMessageContent.create!(account_id: account.id, group_contact_id: group_contact.id, source_id: '3EB0MAT', content: 'foto da obra',
                                processed_message_content: 'foto da obra')
  end
  let!(:rows) do
    conversations.map do |conversation|
      create(:message, account: account, inbox: conversation.inbox, conversation: conversation, content: nil, source_id: '3EB0MAT').tap do |row|
        row.update_columns(group_message_content_id: record.id, content: nil) # rubocop:disable Rails/SkipsModelValidations
      end
    end
  end

  before do
    holder = rows.first
    holder.attachments.create!(account_id: account.id, file_type: :image,
                               file: { io: StringIO.new('png bytes'), filename: 'obra.png', content_type: 'image/png' })
    record.update!(attachments_message_id: holder.id)
  end

  it 'gives every row its own text and file and removes the shared record' do
    expect(described_class.new.perform).to eq(1)

    rows.each(&:reload)
    expect(GroupMessageContent.count).to eq(0)
    expect(rows.map { |row| row[:content] }).to all(eq('foto da obra'))
    expect(rows.map(&:group_message_content_id)).to all(be_nil)
    expect(rows.map { |row| row.attachments.map { |file| file.file.download } }).to all(eq(['png bytes']))
    expect(rows.map { |row| row.attachments.first.file.blob.id }.uniq.size).to eq(2)
  end
end
