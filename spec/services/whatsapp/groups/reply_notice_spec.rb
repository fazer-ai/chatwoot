require 'rails_helper'

# A WhatsApp group contact's conversation in a real inbox that is not the group's replica is never
# answered there, and a phone-paired inbox has no 24-hour window: the conversation says why it is
# closed instead (#1119). Since #1138 the reason is all it carries: a group is answered in its
# replica of each inbox, so there is no other conversation to link to.
RSpec.describe Whatsapp::Groups::ReplyNotice do
  include_context 'with a group in two inboxes'

  let(:agent) { create(:user, account: account, role: :agent) }

  before { create(:inbox_member, user: agent, inbox: first_inbox) }

  def enable(row) = Whatsapp::Groups::Enable.new(contact_inbox: row).perform
  def reason(conversation) = described_class.reason_for(conversation)

  # A conversation opened for the group contact while groups were off: typed individual, so never
  # the group's replica, whatever the group's state later.
  def opened_while_off(row)
    with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') do
      ConversationBuilder.new(contact_inbox: row, params: ActionController::Parameters.new({})).perform
    end
  end

  describe 'a group contact conversation in a real inbox that is not a replica' do
    let!(:old_thread) { opened_while_off(first_row) }

    it 'is closed there, and says it is answered in the replica when the group is on here' do
      enable(first_row)

      expect(old_thread.reload).to have_attributes(group_type: 'individual', can_reply?: false)
      expect(reason(old_thread)).to eq('elsewhere')
    end

    it 'says the group is off here when it is' do
      enable(second_row)

      expect(reason(old_thread.reload)).to eq('group_off')
    end

    it "says the inbox's number left the group" do
      enable(first_row)
      first_row.mark_group_left!

      expect(reason(old_thread.reload)).to eq('number_left')
    end

    it 'says the inbox takes no part in groups after a conversion to Cloud' do
      first_inbox.channel.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations

      expect(reason(old_thread.reload)).to eq('unsupported')
    end
  end

  it 'is nil for the open replica of an inbox the group is on in' do
    enable(first_row)
    replica = thread_in(first_row)
    replica.update_column(:additional_attributes, { ConversationGroupReplica::MARKER => true }) # rubocop:disable Rails/SkipsModelValidations

    expect(Whatsapp::Groups::Replicas.conversation?(replica.reload)).to be(true)
    expect(reason(replica)).to be_nil
  end

  it 'is nil for a conversation the upgrade keeps in the system inbox, which nobody sees' do
    expect(reason(system_thread)).to be_nil
  end

  it 'is nil for an individual conversation' do
    contact = create(:contact, account: account)
    row = create(:contact_inbox, contact: contact, inbox: first_inbox)

    expect(reason(create(:conversation, account: account, inbox: first_inbox, contact: contact, contact_inbox: row))).to be_nil
  end

  it 'is nil while WhatsApp groups are off, and still carried so a merged update clears it' do
    old_thread = opened_while_off(first_row)

    with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') do
      expect(reason(old_thread)).to be_nil
      expect(old_thread.push_event_data).to include(group_reply_reason: nil)
    end
  end

  it 'is pushed again, with no link, to the conversation left in a real inbox when the group is switched' do
    old_thread = opened_while_off(first_row)
    allow(ActionCableBroadcastJob).to receive(:perform_later)

    enable(first_row)

    expect(ActionCableBroadcastJob).to have_received(:perform_later)
      .with(anything, 'conversation.updated', hash_including(id: old_thread.display_id, group_reply_reason: 'elsewhere'))
    expect(old_thread.reload.push_event_data).not_to have_key(:thread_id)
  end

  it 'does not push the group contact conversations outside WhatsApp inboxes on a switch' do
    api_inbox = create(:inbox, account: account)
    api_row = create(:contact_inbox, contact: group_contact, inbox: api_inbox)
    api_thread = create(:conversation, account: account, inbox: api_inbox, contact: group_contact, contact_inbox: api_row)
    allow(ActionCableBroadcastJob).to receive(:perform_later)

    enable(first_row)

    expect(ActionCableBroadcastJob).not_to have_received(:perform_later)
      .with(anything, 'conversation.updated', hash_including(id: api_thread.display_id))
  end

  describe 'the API', type: :request do
    let(:old_thread) { opened_while_off(first_row) }

    before { enable(first_row) }

    it 'gives the reason in the conversation payload, and nothing on other conversations' do
      other = create(:conversation, account: account, inbox: first_inbox)

      get "/api/v1/accounts/#{account.id}/conversations/#{old_thread.display_id}", headers: agent.create_new_auth_token, as: :json
      expect(response.parsed_body['group_reply_reason']).to eq('elsewhere')

      get "/api/v1/accounts/#{account.id}/conversations/#{other.display_id}", headers: agent.create_new_auth_token, as: :json
      expect(response.parsed_body).not_to have_key('group_reply_reason')
    end

    it 'has no endpoint resolving a link to another conversation any more' do
      get "/api/v1/accounts/#{account.id}/conversations/#{old_thread.display_id}/group_reply_notice",
          headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:not_found)
    end
  end
end
