require 'rails_helper'

# A webhook of a WhatsApp group's message says which of the account's numbers it went through:
# the one it was sent by, and the one that delivered it (#1087).
describe Message do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  before { group_on_in(inbox_x, inbox_y) }

  it 'names the inbox an outgoing group message was sent through' do
    message = create(:message, conversation: group_conversation, inbox: system_inbox, account: account, message_type: :outgoing,
                               content: 'oi', sender: agent_of(inbox_x, inbox_y), sent_via_inbox_id: inbox_y.id)

    expect(message.webhook_data[:sent_via_inbox_id]).to eq(inbox_y.id)
  end

  it 'keeps the inbox that delivered an incoming group message' do
    message = group_conversation.messages.incoming.last

    expect(message.webhook_data[:content_attributes][Whatsapp::Groups::Admission::DELIVERED_BY]).to eq(inbox_x.id)
    expect(message.webhook_data[:sent_via_inbox_id]).to be_nil
  end

  it 'leaves an ordinary message as it was' do
    conversation = create(:conversation, account: account, inbox: inbox_x)
    message = create(:message, conversation: conversation, account: account, inbox: inbox_x, message_type: :outgoing)

    expect(message.webhook_data).not_to have_key(:sent_via_inbox_id)
  end
end
