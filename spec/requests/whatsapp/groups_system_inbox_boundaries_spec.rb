require 'rails_helper'

# Where a WhatsApp group's conversation in the account's hidden system inbox (#1050) meets the rest
# of the app: who reaches it besides through an inbox, how its one conversation is opened, what
# the inboxes whose numbers are in it keep, and how the account's other numbers are named when one
# of them acts on a message another one wrote.
describe 'WhatsApp groups system inbox boundaries', type: :request do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent_x) { agent_of(inbox_x) }
  let(:agent_y) { agent_of(inbox_y) }
  let(:agent_xy) { agent_of(inbox_x, inbox_y) }
  let(:agent_z) { agent_of(create(:inbox, account: account)) }
  let(:json) { { 'Content-Type' => 'application/json' } }
  let(:base) { "/api/v1/accounts/#{account.id}" }

  def policy_for(user, record, policy_class = ConversationPolicy)
    account_user = AccountUser.find_by(account: account, user: user)
    policy_class.new({ user: user, account: account, account_user: account_user }, record)
  end

  def row_locks_during(&)
    statements = []
    callback = lambda do |*, payload|
      statements << payload[:sql] if payload[:sql].include?('FOR UPDATE') && payload[:sql].include?('contact_inboxes')
    end
    ActiveSupport::Notifications.subscribed(callback, 'sql.active_record', &)
    statements
  end

  # The group known to both numbers and on in X, with no conversation yet: turned on, nothing kept.
  def group_on_without_thread
    [inbox_x, inbox_y].each_with_index { |inbox, index| deliver(inbox, group_message("SEED#{index}", at: 1.minute.ago)) }
    Whatsapp::Groups::Enable.new(contact_inbox: row_in(inbox_x)).perform
  end

  describe 'opening the one conversation' do
    it 'starts it as a group conversation when the API opens it before any message is kept' do
      group_on_without_thread
      expect(group_conversation).to be_nil

      conversation = ConversationBuilder.new(params: ActionController::Parameters.new({}), contact_inbox: row_in(inbox_x)).perform

      expect(conversation).to be_group_type_group
      expect(conversation.inbox).to eq(system_inbox)
      expect(Whatsapp::Groups::SendAs.group_thread?(conversation)).to be(true)
    end

    it 'looks the conversation up under a lock on the group row when the API opens it' do
      group_on_without_thread

      locks = row_locks_during do
        ConversationBuilder.new(params: ActionController::Parameters.new({}), contact_inbox: row_in(inbox_x)).perform
      end

      expect(locks).not_to be_empty
    end

    it 'looks the conversation up under a lock on the group row when a delivery opens it' do
      group_on_without_thread
      admission = Whatsapp::Groups::Admission.new(inbox: inbox_y, group_contact_inbox: row_in(inbox_y))

      locks = row_locks_during { admission.group_conversation }

      expect(locks).not_to be_empty
      expect(group_conversation).to be_present
    end

    it 'addresses the group row by the group id even when an API inbox row of the contact came first' do
      deliver(inbox_x, group_message('SEED', at: 1.minute.ago))
      api_inbox = create(:inbox, account: account, channel: create(:channel_api, account: account))
      ContactInbox.where(contact: group_contact).delete_all
      create(:contact_inbox, contact: group_contact, inbox: api_inbox, source_id: SecureRandom.uuid)
      create(:contact_inbox, contact: group_contact, inbox: inbox_x, source_id: group_source_id)

      expect(Whatsapp::Groups::SystemInbox.row_for!(group_contact).source_id).to eq(group_source_id)
    end
  end

  describe 'turning a group on' do
    it 'undoes the change when its history boundary cannot be written' do
      deliver(inbox_x, group_message('SEED', at: 1.minute.ago))
      row = row_in(inbox_x)
      Whatsapp::Groups::SystemInbox.row_for!(group_contact)
      failing = instance_double(ContactInbox, group_filed_since: nil)
      allow(failing).to receive(:update!).and_raise(ActiveRecord::RecordInvalid)

      expect do
        Whatsapp::Groups::SystemInbox.resume_filing!(group_contact) do
          row.update!(group_enabled: true)
          allow(Whatsapp::Groups::SystemInbox).to receive(:row_for!).and_return(failing)
        end
      end.to raise_error(ActiveRecord::RecordInvalid)

      expect(row.reload.group_enabled).to be(false)
    end
  end

  describe 'a conversation of the group contact outside the system inbox' do
    let!(:old_thread) do
      deliver(inbox_x, group_message('SEED', at: 1.minute.ago))
      create(:conversation, account: account, inbox: inbox_x, contact: group_contact, contact_inbox: row_in(inbox_x), group_type: :group)
    end

    let(:system_thread) { Conversation.find_by!(inbox: system_inbox, contact: group_contact) }

    before do
      group_on_in(inbox_y, seen_by: [inbox_y])
      deliver(inbox_y, group_message('OPEN-Y', at: 30.seconds.from_now))
    end

    it 'is not shared with the inboxes the group is on in' do
      expect(Conversation.through_inboxes([inbox_y.id])).not_to include(old_thread)
      expect(Conversation.where(GroupAudience.sql_through(Inbox.where(id: inbox_y.id).select(:id).to_sql))).not_to include(old_thread)
      expect(old_thread.audience_inbox_ids).to eq([inbox_x.id])
      expect(policy_for(agent_y, old_thread).show?).to be(false)
      expect(Conversation.through_inboxes([inbox_y.id])).to include(system_thread)
    end
  end

  describe 'reaching the group through a team' do
    let(:team) { create(:team, account: account) }

    before do
      group_on_in(inbox_x)
      create(:team_member, team: team, user: agent_z)
      group_conversation.update!(team: team)
    end

    it 'gives a team member with no inbox the group is on in no access' do
      expect(policy_for(agent_z, group_conversation).show?).to be(false)
      scheduled = build(:scheduled_message, conversation: group_conversation, account: account, inbox: system_inbox)
      expect(policy_for(agent_z, scheduled, ScheduledMessagePolicy).index?).to be(false)
      expect(NotificationFinder.new(agent_z, account).conversation_accessible?(group_conversation.id)).to be(false)
    end

    it 'leaves it to administrators once it is off everywhere, the team notwithstanding' do
      group_off_in(inbox_x)
      expect(policy_for(agent_z, group_conversation).show?).to be(false)
      expect(policy_for(agent_x, group_conversation).show?).to be(false)
      expect(policy_for(admin, group_conversation).show?).to be(true)
    end

    it 'still lets a team reach an ordinary conversation of its own' do
      ordinary = create(:conversation, account: account, inbox: create(:inbox, account: account), team: team)
      expect(policy_for(agent_z, ordinary).show?).to be(true)
      expect(NotificationFinder.new(agent_z, account).conversation_accessible?(ordinary.id)).to be(true)
    end
  end

  describe 'the rows of the inboxes in the group' do
    it 'are kept by the stale contact inbox cleanup, though they hold no conversation' do
      group_on_in(inbox_x)
      row = row_in(inbox_x)
      row.update_columns(created_at: 100.days.ago) # rubocop:disable Rails/SkipsModelValidations

      with_modified_env(REMOVE_STALE_CONTACT_INBOX_JOB_STATUS: 'true') { Internal::RemoveStaleContactInboxesService.new.perform }

      expect(ContactInbox.exists?(row.id)).to be(true)
    end

    it 'leave an ordinary stale row to the cleanup' do
      contact = create(:contact, account: account)
      stale = create(:contact_inbox, contact: contact, inbox: inbox_x)
      stale.update_columns(created_at: 100.days.ago) # rubocop:disable Rails/SkipsModelValidations

      with_modified_env(REMOVE_STALE_CONTACT_INBOX_JOB_STATUS: 'true') { Internal::RemoveStaleContactInboxesService.new.perform }

      expect(ContactInbox.exists?(stale.id)).to be(false)
    end
  end

  describe 'coverage of a number whose live traffic is a group' do
    it 'counts what the number delivered live into the group conversation' do
      group_on_in(inbox_x)
      expect(Whatsapp::Session::Inbound::Coverage.watermark(inbox_x)).to be_within(5.seconds).of(Time.current)
    end

    it 'does not count what another number delivered' do
      group_on_in(inbox_x, seen_by: [inbox_x])
      expect(Whatsapp::Session::Inbound::Coverage.watermark(inbox_y)).to be_nil
    end

    it 'does not count an imported group message' do
      group_on_in(inbox_x, seen_by: [inbox_x])
      group_conversation.messages.find_each do |message|
        marks = { Whatsapp::Groups::Admission::DELIVERED_BY => inbox_y.id, 'imported' => true }
        message.update_columns(content_attributes: message.content_attributes.merge(marks)) # rubocop:disable Rails/SkipsModelValidations
      end
      expect(Whatsapp::Session::Inbound::Coverage.watermark(inbox_y)).to be_nil
    end
  end

  describe 'a reply queued in a group when groups are switched off' do
    it 'reaches no channel, never the system inbox API channel' do
      group_on_in(inbox_x)
      message = create(:message, conversation: group_conversation, inbox: system_inbox, account: account, message_type: :outgoing,
                                 sender: agent_x, sent_via_inbox_id: inbox_x.id, source_id: 'WA-Q')

      with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') do
        expect(SendReplyJob.routing_channel(message)).to be_nil
      end
    end
  end

  describe 'a queued group send rechecked right before it goes out' do
    before { group_on_in(inbox_x) }

    let(:message) do
      Current.user = agent_x
      create(:message, conversation: group_conversation, inbox: system_inbox, account: account, message_type: :outgoing,
                       sender: agent_x, sent_via_inbox_id: inbox_x.id, content: 'oi')
    ensure
      Current.reset
    end

    it 'is allowed while nothing changed' do
      expect(Whatsapp::Groups::SendAs.still_allowed?(message)).to be(true)
    end

    it 'is refused once the group was blocked' do
      message
      group_contact.update!(blocked: true)
      expect(Whatsapp::Groups::SendAs.still_allowed?(message.reload)).to be(false)
    end

    it 'is refused once its author is gone, since nobody answers for it' do
      message.update_columns(sender_id: nil, sender_type: nil) # rubocop:disable Rails/SkipsModelValidations
      expect(Whatsapp::Groups::SendAs.still_allowed?(message.reload)).to be(false)
    end

    it 'is held to whoever queued it again, not to its author' do
      message
      Current.user = agent_xy
      message.update!(content_attributes: message.content_attributes.merge(Whatsapp::Groups::SendAs.queued_by(agent_xy)))
      Current.reset
      agent_x.inbox_members.find_by(inbox: inbox_x).destroy!
      expect(Whatsapp::Groups::SendAs.still_allowed?(message.reload)).to be(true)

      agent_xy.inbox_members.find_by(inbox: inbox_x).destroy!
      expect(Whatsapp::Groups::SendAs.still_allowed?(message.reload)).to be(false)
    end

    it 'is refused once its author lost access to the number' do
      message
      agent_x.inbox_members.find_by(inbox: inbox_x).destroy!
      expect(Whatsapp::Groups::SendAs.still_allowed?(message.reload)).to be(false)
    end
  end

  describe 'reacting' do
    before do
      group_on_in(inbox_x, inbox_y)
      stub_request(:post, %r{\.baileys\.test/connections/\+?\d+/send-message})
        .to_return(status: 200, body: { data: { key: { id: 'WA-R' } } }.to_json, headers: json)
      stub_request(:get, /gravatar\.com/).to_return(status: 404)
    end

    let(:conversation_path) { "#{base}/conversations/#{group_conversation.display_id}" }

    it 'refuses a pick that names no inbox instead of reacting through another number' do
      target = group_conversation.messages.incoming.where.not(source_id: nil).first

      expect do
        post "#{conversation_path}/messages/#{target.id}/reactions", params: { emoji: '👍', send_as_inbox_id: 999_999 },
                                                                     headers: agent_y.create_new_auth_token, as: :json
      end.not_to(change { group_conversation.messages.count })
      expect(response).not_to have_http_status(:ok)
    end

    it 'holds a reaction one agent replaced to that agent, not to the one who reacted first' do
      target = group_conversation.messages.incoming.where.not(source_id: nil).first
      post "#{conversation_path}/messages/#{target.id}/reactions", params: { emoji: '👍', send_as_inbox_id: inbox_x.id },
                                                                   headers: agent_x.create_new_auth_token, as: :json
      post "#{conversation_path}/messages/#{target.id}/reactions", params: { emoji: '🎉', send_as_inbox_id: inbox_x.id },
                                                                   headers: agent_xy.create_new_auth_token, as: :json
      expect(response).to have_http_status(:ok)
      reaction = group_conversation.messages.where(sent_via_inbox_id: inbox_x.id).where("content_attributes::text LIKE '%is_reaction%'").sole

      agent_x.inbox_members.find_by(inbox: inbox_x).destroy!
      expect(Whatsapp::Groups::SendAs.still_allowed?(reaction.reload)).to be(true)
      agent_xy.inbox_members.find_by(inbox: inbox_x).destroy!
      expect(Whatsapp::Groups::SendAs.still_allowed?(reaction.reload)).to be(false)
    end

    it 'holds a retry to the agent who retried it' do
      message = create(:message, conversation: group_conversation, inbox: system_inbox, account: account, message_type: :outgoing,
                                 sender: agent_x, sent_via_inbox_id: inbox_x.id, content: 'falhou', status: :failed)
      post "#{conversation_path}/messages/#{message.id}/retry_send_as", headers: agent_xy.create_new_auth_token, as: :json
      expect(response).to have_http_status(:ok)

      agent_x.inbox_members.find_by(inbox: inbox_x).destroy!
      expect(Whatsapp::Groups::SendAs.still_allowed?(message.reload)).to be(true)
      agent_xy.inbox_members.find_by(inbox: inbox_x).destroy!
      expect(Whatsapp::Groups::SendAs.still_allowed?(message.reload)).to be(false)
    end

    it 'names the number that wrote the target when another number reacts to it' do
      deliver(inbox_x, group_message('PHONE-X', from_me: true, text: 'digitado no celular de X'))
      target = group_conversation.messages.find_by!(source_id: 'PHONE-X')
      expect(target.sent_via_inbox_id).to eq(inbox_x.id)

      perform_enqueued_jobs(except: [WebhookJob]) do
        post "#{conversation_path}/messages/#{target.id}/reactions", params: { emoji: '👍', send_as_inbox_id: inbox_y.id },
                                                                     headers: agent_xy.create_new_auth_token, as: :json
      end

      expect(response).to have_http_status(:ok)
      sent = a_request(:post, %r{y\.baileys\.test/connections/\+?\d+/send-message}).with do |request|
        key = JSON.parse(request.body).dig('messageContent', 'react', 'key')
        key && key['id'] == 'PHONE-X' && key['fromMe'] == false && key['participant'].to_s.start_with?('5511900000001')
      end
      expect(sent).to have_been_made
    end

    it 'keeps its own number as the author of what it wrote' do
      deliver(inbox_y, group_message('PHONE-Y', from_me: true, text: 'digitado no celular de Y'))
      target = group_conversation.messages.find_by!(source_id: 'PHONE-Y')

      perform_enqueued_jobs(except: [WebhookJob]) do
        post "#{conversation_path}/messages/#{target.id}/reactions", params: { emoji: '👍', send_as_inbox_id: inbox_y.id },
                                                                     headers: agent_xy.create_new_auth_token, as: :json
      end

      sent = a_request(:post, %r{y\.baileys\.test/connections/\+?\d+/send-message}).with do |request|
        key = JSON.parse(request.body).dig('messageContent', 'react', 'key')
        key && key['id'] == 'PHONE-Y' && key['fromMe'] == true && !key.key?('participant')
      end
      expect(sent).to have_been_made
    end
  end
end
