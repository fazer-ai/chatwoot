require 'rails_helper'

# Each inbox turns a group on or off on its own. The group's one conversation is kept in one of
# the inboxes it is on in, and moves, the same conversation with its whole history, when that
# inbox turns it off while another keeps it on. Off everywhere, it stays where it was and files
# nothing until it is turned on again.
RSpec.describe 'Whatsapp::Groups::Enable and Disable' do # rubocop:disable RSpec/DescribeClass
  include_context 'with a group in two inboxes'

  let(:first_agent) { create(:user, account: account, role: :agent) }
  let(:second_agent) { create(:user, account: account, role: :agent) }

  before do
    create(:inbox_member, user: first_agent, inbox: first_inbox)
    create(:inbox_member, user: second_agent, inbox: second_inbox)
  end

  def enable(row) = Whatsapp::Groups::Enable.new(contact_inbox: row).perform
  def disable(row) = Whatsapp::Groups::Disable.new(contact_inbox: row).perform

  describe Whatsapp::Groups::Enable do
    it 'makes the first inbox the group is turned on in keep its conversation' do
      expect(enable(first_row)).to be(true)

      expect(first_row.reload).to be_group_owner
      expect(first_row.group_filed_since).to be_within(5.seconds).of(Time.current)
    end

    it 'turns it on in a second inbox without moving anything' do
      enable(first_row)

      expect(enable(second_row)).to be(false)

      expect(second_row.reload).to be_group_shown
      expect(first_row.reload).to be_group_owner
    end

    it 'refuses an inbox whose number left the group' do
      second_row.mark_group_left!

      expect { enable(second_row) }.to raise_error(Whatsapp::Groups::Enable::NotAMember)
      expect(second_row.reload).to be_group_hidden
    end

    it 'resumes the same conversation in the inbox it is turned back on in, and keeps nothing sent while it was off' do
      enable(first_row)
      thread = thread_in(first_row)
      disable(first_row)

      travel(1.minute) { enable(second_row) }

      expect(thread.reload.inbox).to eq(second_inbox)
      expect(thread.contact_inbox).to eq(second_row)
      expect(thread).to be_open
      admission = Whatsapp::Groups::Admission.new(inbox: second_inbox, group_contact_inbox: second_row.reload)
      expect(admission.admits_history_at?(30.seconds.from_now)).to be(false)
      expect(admission.admits_history_at?(2.minutes.from_now)).to be(true)
    end
  end

  describe Whatsapp::Groups::Disable do
    before do
      enable(first_row)
      enable(second_row)
    end

    let!(:thread) { thread_in(first_row) }
    let!(:said) { create(:message, conversation: thread, account: account, inbox: first_inbox, message_type: :incoming, content: 'oi') }
    let!(:replied) { create(:message, conversation: thread, account: account, inbox: first_inbox, message_type: :outgoing, content: 'olá') }

    it 'turns it off in an inbox that does not keep the conversation, and nothing else changes' do
      disable(second_row)

      expect(second_row.reload).to be_group_hidden
      expect(first_row.reload).to be_group_owner
      expect(thread.reload.inbox).to eq(first_inbox)
    end

    it 'moves the same conversation, with its whole history and unresolved, when the inbox keeping it turns it off' do
      expect { disable(first_row) }.not_to change(Conversation, :count)

      expect(second_row.reload).to be_group_owner
      expect(first_row.reload).to be_group_hidden
      expect(thread.reload).to have_attributes(inbox_id: second_inbox.id, contact_inbox_id: second_row.id, status: 'open')
      expect([said.reload.inbox_id, replied.reload.inbox_id]).to all(eq(second_inbox.id))
      expect(thread.messages.count).to eq(2)
    end

    it 'keeps the number each reply went out through when the conversation moves' do
      disable(first_row)

      expect(replied.reload.sent_via_inbox_id).to eq(first_inbox.id)
      expect(said.reload.sent_via_inbox_id).to be_nil
    end

    it 'keeps the assignee who still sees the conversation through an inbox the group is on in' do
      both = create(:user, account: account, role: :agent)
      create(:inbox_member, user: both, inbox: first_inbox)
      create(:inbox_member, user: both, inbox: second_inbox)
      thread.update!(assignee: both)

      disable(first_row)

      expect(thread.reload.assignee).to eq(both)
    end

    it 'leaves it unassigned when the assignee no longer sees it' do
      thread.update!(assignee: first_agent)

      disable(first_row)

      expect(thread.reload.assignee).to be_nil
    end

    it 'keeps an administrator as assignee' do
      admin = create(:user, account: account, role: :administrator)
      thread.update!(assignee: admin)

      disable(first_row)

      expect(thread.reload.assignee).to eq(admin)
    end

    it 'stops showing it to agents of the inbox it was turned off in, and keeps showing it to the others' do
      disable(first_row)

      visible = ->(user) { Conversations::PermissionFilterService.new(account.conversations, user, account).perform }
      expect(visible.call(second_agent)).to include(thread)
      expect(visible.call(first_agent)).not_to include(thread)
    end

    it 'leaves the conversation where it is, open, when the last inbox turns it off, and files nothing more' do
      disable(second_row)
      disable(first_row)

      expect(thread.reload).to have_attributes(inbox_id: first_inbox.id, status: 'open')
      expect(thread.group_disabled?).to be(true)
      expect(thread.can_reply?).to be(false)
      expect(Whatsapp::Groups::Admission.new(inbox: first_inbox, group_contact_inbox: first_row.reload)).not_to be_filed
    end

    it 'never resolves the conversation' do
      expect { disable(first_row) }.not_to(change { thread.reload.status })
      expect { disable(second_row) }.not_to(change { thread.reload.status })
    end

    it 'turns it off everywhere at once, keeping the conversation where it is' do
      described_class.everywhere(group_contact)

      expect([first_row.reload, second_row.reload]).to all(be_group_hidden)
      expect(thread.reload).to have_attributes(inbox_id: first_inbox.id, status: 'open')
    end

    # What the old inbox received was its delivery: the inbox the conversation moved to was not
    # necessarily connected then, and its next sync must still find what it missed.
    it 'does not count what the old inbox received as coverage of the inbox the conversation moves to' do
      said.update!(source_id: 'WAMID-RECEIVED-1', content_attributes: { 'external_created_at' => 1 })

      disable(first_row)

      expect(said.reload.content_attributes).to include(Whatsapp::Groups::Admission::DELIVERED_BY => first_inbox.id, 'external_created_at' => 1)
      expect(Whatsapp::Session::Inbound::Coverage.watermark(second_inbox)).to be_nil
    end

    it 'hands the conversation to another inbox the group is on in when the number keeping it leaves the group' do
      perform_enqueued_jobs(only: Whatsapp::Groups::HandOverJob) { first_row.reload.mark_group_left! }

      expect(second_row.reload).to be_group_owner
      expect(thread.reload).to have_attributes(inbox_id: second_inbox.id, contact_inbox_id: second_row.id)
      expect(Whatsapp::Groups::Admission.new(inbox: second_inbox, group_contact_inbox: second_row)).to be_filed
    end

    it 'keeps filing what arrives before the handover runs, and keeps the boundary where it was' do
      boundary = first_row.reload.group_filed_since
      first_row.update_columns(group_left_at: Time.current) # rubocop:disable Rails/SkipsModelValidations

      expect(Whatsapp::Groups::Admission.new(inbox: second_inbox, group_contact_inbox: second_row.reload)).to be_filed

      described_class.hand_over(group_contact)

      expect(second_row.reload).to be_group_owner
      expect(second_row.group_filed_since).to be_within(1.second).of(boundary)
    end

    it 'leaves the conversation unassigned when the inbox it is turned off in was how the assignee saw it' do
      thread.update!(assignee: second_agent)

      disable(second_row)

      expect(thread.reload).to have_attributes(inbox_id: first_inbox.id, assignee_id: nil)
    end

    it 'keeps an assignee who still sees it when the inbox it is turned off in does not keep it' do
      thread.update!(assignee: first_agent)

      disable(second_row)

      expect(thread.reload.assignee).to eq(first_agent)
    end

    it 'leaves it unassigned when it is turned off everywhere and the assignee no longer sees it' do
      thread.update!(assignee: second_agent)

      described_class.everywhere(group_contact)

      expect(thread.reload.assignee).to be_nil
    end

    it 'tells open dashboards when the group is turned off in its last inbox, with nothing moved' do
      disable(second_row)
      allow(ActionCableBroadcastJob).to receive(:perform_later)

      disable(first_row)

      expect(ActionCableBroadcastJob).to have_received(:perform_later)
        .with(include(first_agent.pubsub_token), 'conversation.updated', hash_including(id: thread.display_id, group_disabled: true))
    end

    it 'lands a conversation started for the group through another inbox in its one conversation' do
      started = ConversationBuilder.new(contact_inbox: second_row, params: ActionController::Parameters.new({})).perform

      expect(started).to eq(thread)
      expect(group_contact.conversations.group_type_group.count).to eq(1)
    end

    it 'takes the conversation over when an inbox it is already on in is turned on again after the keeper left' do
      first_row.reload.update_columns(group_left_at: Time.current) # rubocop:disable Rails/SkipsModelValidations

      enable(second_row)

      expect(second_row.reload).to be_group_owner
      expect(thread.reload.inbox).to eq(second_inbox)
    end

    it 'moves the conversation past an inbox whose number left the group' do
      third_inbox = create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox
      third_row = create(:contact_inbox, contact: group_contact, inbox: third_inbox, source_id: '120363000000000009')
      enable(third_row)
      second_row.mark_group_left!

      disable(first_row)

      expect(third_row.reload).to be_group_owner
      expect(thread.reload.inbox).to eq(third_inbox)
    end
  end
end
