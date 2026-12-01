require 'rails_helper'

RSpec.describe Whatsapp::Groups::Admission do
  subject(:admission) { described_class.new(inbox: second_inbox, group_contact_inbox: second_row) }

  include_context 'with a group in two inboxes'

  before { first_row.update!(group_role: :owner) }

  it 'files a group another inbox owns in that inbox' do
    expect(admission).to be_filed
    expect(admission).to be_relayed
    expect(admission.owner_inbox).to eq(first_inbox)
  end

  it 'files nothing for a blocked group' do
    group_contact.update!(blocked: true)

    expect(admission).not_to be_filed
  end

  it 'finds a message the owner reserved the id for but has not confirmed' do
    reserved = create(:message, conversation: thread_in(first_row), account: account, inbox: first_inbox, message_type: :outgoing,
                                content_attributes: { pending_source_id: '3EB0RESERVED' })

    expect(admission.stored_message('3EB0RESERVED')).to eq(reserved)
  end

  it 'fetches the file of a relayed message through the inbox that delivered it' do
    message = create(:message, conversation: thread_in(first_row), account: account, inbox: first_inbox,
                               content_attributes: { described_class::DELIVERED_BY => second_inbox.id })

    expect(described_class.media_channel(message)).to eq(second_inbox.channel)
  end

  it 'records activity at most once a minute' do
    admission.record_activity!(at: Time.current)
    first = second_row.reload.group_last_activity_at

    admission.record_activity!(at: 30.seconds.from_now)

    expect(second_row.reload.group_last_activity_at).to eq(first)
  end
end
