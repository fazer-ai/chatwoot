require 'rails_helper'

RSpec.describe Whatsapp::Groups::OwnerChange do
  include_context 'with a group in two inboxes'

  it 'syncs the roster of a group nobody owned yet, once' do
    described_class.new(contact_inbox: first_row).perform

    expect(first_row.reload).to be_group_owner
    expect(Contacts::SyncGroupJob).to have_received(:perform_later).with(group_contact, channel: first_inbox.channel).once
  end

  it "moves the previous owner's conversation and its history to the new owner" do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row)
    message = create(:message, conversation: conversation, account: account, inbox: first_inbox)

    described_class.new(contact_inbox: second_row).perform

    expect(first_row.reload).to be_group_hidden
    expect(second_row.reload).to be_group_owner
    expect(conversation.reload.inbox).to eq(second_inbox)
    expect(conversation.contact_inbox).to eq(second_row)
    expect(message.reload.inbox).to eq(second_inbox)
    expect(Contacts::SyncGroupJob).not_to have_received(:perform_later)
  end

  it 'unassigns an agent who cannot see the new inbox' do
    first_row.update!(group_role: :owner)
    agent = create(:user, account: account, role: :agent)
    create(:inbox_member, user: agent, inbox: first_inbox)
    conversation = thread_in(first_row)
    conversation.update!(assignee: agent)

    described_class.new(contact_inbox: second_row).perform

    expect(conversation.reload.assignee).to be_nil
  end

  it 'refuses a contact that is not a group' do
    person = create(:contact, account: account)
    row = create(:contact_inbox, contact: person, inbox: first_inbox)

    expect { described_class.new(contact_inbox: row).perform }.to raise_error(Whatsapp::Groups::OwnerChange::NotAGroup)
  end
end
