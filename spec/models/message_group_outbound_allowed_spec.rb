require 'rails_helper'

# The one rule every outgoing message in a WhatsApp group is held to (Message#group_outbound_allowed,
# #1050 M5): it names the number it leaves through, a real inbox the group is on in, whose number is
# still in it, that the person acting has access to. Nothing else sends in a group.
describe Message, '#group_outbound_allowed' do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:agent_x) { agent_of(inbox_x) }
  let(:agent_y) { agent_of(inbox_y) }
  let(:admin) { create(:user, account: account, role: :administrator) }

  before { group_on_in(inbox_x, inbox_y) }

  def build_outgoing(sender:, via:, **attrs)
    group_conversation.messages.new(
      { account: account, inbox: system_inbox, message_type: :outgoing, content: 'resposta', sender: sender,
        sent_via_inbox_id: via&.id }.merge(attrs)
    )
  end

  it '[M5] accepts a number the group is on in, still in it, that the sender has access to' do
    expect(build_outgoing(sender: agent_x, via: inbox_x)).to be_valid
    expect(build_outgoing(sender: admin, via: inbox_y)).to be_valid
  end

  it '[M5] refuses a message that names no number: there is no default' do
    message = build_outgoing(sender: agent_x, via: nil)
    expect(message).not_to be_valid
    expect(message.errors[:sent_via_inbox_id]).to include(I18n.t('errors.whatsapp.send_as_not_allowed'))
  end

  it '[M5] refuses a number the sender has no access to' do
    expect(build_outgoing(sender: agent_x, via: inbox_y)).not_to be_valid
  end

  it '[M5] refuses the system inbox itself, which has no number' do
    expect(build_outgoing(sender: admin, via: system_inbox)).not_to be_valid
  end

  it '[M5] refuses a number the group is off in' do
    group_off_in(inbox_y)
    expect(build_outgoing(sender: admin, via: inbox_y)).not_to be_valid
  end

  it '[M5] refuses a number that left the group' do
    row_in(inbox_y).mark_group_left!
    expect(build_outgoing(sender: admin, via: inbox_y)).not_to be_valid
  end

  it "[M5] refuses another account's inbox" do
    other = create(:inbox, account: create(:account))
    expect(build_outgoing(sender: admin, via: other)).not_to be_valid
  end

  it '[M5] [A15] refuses a message with no person behind it (a bot, an automation, an API client)' do
    expect(build_outgoing(sender: nil, via: inbox_x)).not_to be_valid
    expect(build_outgoing(sender: create(:agent_bot), via: inbox_x)).not_to be_valid
  end

  it '[M5] holds templates to the same rule' do
    expect(build_outgoing(sender: agent_x, via: inbox_y, message_type: :template)).not_to be_valid
  end

  it '[M5] leaves private notes and what the inbound path records alone' do
    expect(build_outgoing(sender: agent_x, via: nil, private: true)).to be_valid
    expect(build_outgoing(sender: nil, via: inbox_y, source_id: 'WA-ECHO', provider_ingested: true)).to be_valid
  end

  # A provider id alone is no proof the provider reported the row: the API takes one from the client (#1064).
  it '[M5] holds a message with a provider id to the rule unless a WhatsApp writer stored it' do
    expect(build_outgoing(sender: nil, via: inbox_y, source_id: 'WA-ECHO')).not_to be_valid
    expect(build_outgoing(sender: agent_x, via: inbox_y, source_id: 'WA-ECHO')).not_to be_valid
  end

  it '[M5] [A22] [A30] checks a change a person makes later, against the person making it' do
    message = build_outgoing(sender: agent_x, via: inbox_x)
    message.save!
    Current.user = agent_y
    expect(message.update(content: 'editada')).to be(false)
    Current.user = agent_x
    expect(message.update(content: 'editada')).to be(true)
  ensure
    Current.reset
  end

  it '[M5] never lets the number of a message change after it is written' do
    message = build_outgoing(sender: admin, via: inbox_x)
    message.save!
    Current.user = admin
    expect(message.update(sent_via_inbox_id: inbox_y.id)).to be(false)
  ensure
    Current.reset
  end

  it '[M5] does not apply outside a group, or with groups switched off' do
    plain = create(:conversation, account: account, inbox: inbox_x)
    expect(plain.messages.new(account: account, inbox: inbox_x, message_type: :outgoing, content: 'x', sender: agent_x)).to be_valid

    with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') do
      expect(build_outgoing(sender: agent_x, via: nil)).to be_valid
    end
  end
end
