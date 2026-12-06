require 'rails_helper'

# Each inbox turns a group on or off on its own, which only changes who sees the group's one
# conversation, kept in the account's system inbox, and which numbers can answer it. Nothing
# moves. Off everywhere, the conversation stays, seen by administrators only, and nothing is filed
# until the group is turned on again.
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
  def visible(user) = Conversations::PermissionFilterService.new(account.conversations, user, account).perform

  describe Whatsapp::Groups::Enable do
    it 'turns it on in the first inbox, creating the system inbox and its row, and starts keeping the group' do
      expect(Whatsapp::Groups::SystemInbox.find(account)).to be_nil

      expect(enable(first_row)).to be(true)

      expect(first_row.reload).to be_group_enabled
      expect(system_row.group_filed_since).to be_within(5.seconds).of(Time.current)
      expect(Whatsapp::Groups::Admission.kept?(group_contact)).to be(true)
    end

    it 'turns it on in a second inbox without moving the boundary' do
      enable(first_row)
      boundary = system_row.group_filed_since

      travel(1.minute) { expect(enable(second_row)).to be(true) }

      expect(second_row.reload).to be_group_enabled
      expect(system_row.reload.group_filed_since).to eq(boundary)
    end

    it 'does nothing for an inbox it is already on in' do
      enable(first_row)
      expect(enable(first_row)).to be(false)
    end

    it 'refuses an inbox whose number left the group' do
      second_row.mark_group_left!

      expect { enable(second_row) }.to raise_error(Whatsapp::Groups::Enable::NotAMember)
      expect(second_row.reload).not_to be_group_enabled
    end

    it 'refuses an inbox whose provider takes no part in groups' do
      second_inbox.channel.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations

      expect { enable(second_row.reload) }.to raise_error(Whatsapp::Groups::Enable::NotAMember)
    end

    it 'resumes the same conversation turned on again in another inbox, and keeps nothing sent while it was off' do
      enable(first_row)
      thread = system_thread
      disable(first_row)

      travel(1.minute) { enable(second_row) }

      expect(thread.reload.inbox).to eq(system_row.inbox)
      expect(thread).to be_open
      admission = Whatsapp::Groups::Admission.new(inbox: second_inbox, group_contact_inbox: second_row.reload)
      expect(admission.admits_history_at?(30.seconds.from_now)).to be(false)
      expect(admission.admits_history_at?(2.minutes.from_now)).to be(true)
    end

    it 'shows the conversation to the agents of the inbox it is turned on in' do
      enable(first_row)
      thread = system_thread
      expect(visible(second_agent)).not_to include(thread)

      enable(second_row)

      expect(visible(second_agent)).to include(thread)
    end
  end

  describe Whatsapp::Groups::Disable do
    before do
      enable(first_row)
      enable(second_row)
    end

    let!(:thread) { system_thread }
    let!(:said) { create(:message, conversation: thread, account: account, inbox: thread.inbox, message_type: :incoming, content: 'oi') }

    it 'turns it off in one inbox and nothing moves' do
      expect { disable(first_row) }.not_to change(Conversation, :count)

      expect(first_row.reload).not_to be_group_enabled
      expect(second_row.reload).to be_group_enabled
      expect(thread.reload).to have_attributes(inbox_id: system_row.inbox_id, contact_inbox_id: system_row.id, status: 'open')
      expect(said.reload.inbox_id).to eq(system_row.inbox_id)
    end

    it 'stops showing it to agents of the inbox it was turned off in, and keeps showing it to the others' do
      disable(first_row)

      expect(visible(second_agent)).to include(thread)
      expect(visible(first_agent)).not_to include(thread)
    end

    it 'keeps the assignee who still sees it through an inbox the group is on in' do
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

    it 'keeps an assignee who still sees it when another inbox turns it off' do
      thread.update!(assignee: first_agent)

      disable(second_row)

      expect(thread.reload.assignee).to eq(first_agent)
    end

    it 'keeps an administrator as assignee' do
      admin = create(:user, account: account, role: :administrator)
      thread.update!(assignee: admin)

      disable(first_row)
      disable(second_row)

      expect(thread.reload.assignee).to eq(admin)
    end

    it 'leaves the conversation where it is, open, for administrators only, when the last inbox turns it off, and files nothing more' do
      admin = create(:user, account: account, role: :administrator)
      disable(second_row)
      disable(first_row)

      expect(thread.reload).to have_attributes(inbox_id: system_row.inbox_id, status: 'open')
      expect(thread.group_disabled?).to be(true)
      expect(thread.can_reply?).to be(false)
      expect(visible(first_agent)).not_to include(thread)
      expect(visible(admin)).to include(thread)
      expect(Whatsapp::Groups::Admission.new(inbox: first_inbox, group_contact_inbox: first_row.reload)).not_to be_filed
    end

    it 'never resolves the conversation' do
      expect { disable(first_row) }.not_to(change { thread.reload.status })
      expect { disable(second_row) }.not_to(change { thread.reload.status })
    end

    it 'turns it off everywhere at once, keeping the conversation where it is' do
      described_class.everywhere(group_contact)

      expect([first_row.reload, second_row.reload]).to all(satisfy { |row| !row.group_enabled? })
      expect(thread.reload).to have_attributes(inbox_id: system_row.inbox_id, status: 'open')
    end

    it 'leaves it unassigned when it is turned off everywhere and the assignee no longer sees it' do
      thread.update!(assignee: second_agent)

      described_class.everywhere(group_contact)

      expect(thread.reload.assignee).to be_nil
    end

    it 'tells open dashboards when the group is turned off in its last inbox, with nothing moved' do
      admin = create(:user, account: account, role: :administrator)
      disable(second_row)
      allow(ActionCableBroadcastJob).to receive(:perform_later)

      disable(first_row)

      expect(ActionCableBroadcastJob).to have_received(:perform_later)
        .with(include(admin.pubsub_token), 'conversation.updated', hash_including(id: thread.display_id, group_disabled: true))
    end

    it 'lands a conversation started for the group through either inbox in its one conversation' do
      [first_row, second_row].each do |row|
        started = ConversationBuilder.new(contact_inbox: row, params: ActionController::Parameters.new({})).perform
        expect(started).to eq(thread)
      end
      expect(group_contact.conversations.group_type_group.count).to eq(1)
    end
  end

  describe 'a number leaving the group' do
    before do
      enable(first_row)
      enable(second_row)
    end

    let!(:thread) { system_thread }

    it 'stops counting the inbox, keeps the conversation where it is, and keeps the group while another number has it' do
      first_row.mark_group_left!

      expect(thread.reload.inbox_id).to eq(system_row.inbox_id)
      expect(thread.audience_inbox_ids).not_to include(first_inbox.id)
      expect(visible(first_agent)).not_to include(thread)
      expect(Whatsapp::Groups::Admission.kept?(group_contact)).to be(true)
    end

    it 'leaves unassigned an assignee who saw it only through that inbox' do
      thread.update!(assignee: first_agent)

      first_row.mark_group_left!

      expect(thread.reload.assignee).to be_nil
    end

    it 'stops keeping the group when the last number it was on through leaves' do
      first_row.mark_group_left!
      second_row.mark_group_left!

      expect(Whatsapp::Groups::Admission.kept?(group_contact)).to be(false)
      expect(thread.reload.group_disabled?).to be(true)
    end

    it 'counts the inbox again when the number comes back' do
      first_row.mark_group_left!
      first_row.reload.mark_group_rejoined!

      expect(thread.reload.audience_inbox_ids).to include(first_inbox.id)
    end
  end
end
