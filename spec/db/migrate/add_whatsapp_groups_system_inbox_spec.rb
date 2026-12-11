require 'rails_helper'
require Rails.root.join('db/migrate/20261205231847_add_whatsapp_groups_system_inbox.rb')

# The upgrade from a release that already used WhatsApp groups (the owner model, `group_role`)
# keeps them (#1083): the schema is taken back to before the system inbox, filled the way that
# release left it, and migrated forward.
RSpec.describe AddWhatsappGroupsSystemInbox do
  # The system inbox path this migration built; the move to replicas after it is #1134's own spec.
  include_context 'with groups filed as the system inbox release did'

  let(:account) { create(:account) }
  let(:owner_inbox) { baileys_inbox }
  let(:reply_inbox) { baileys_inbox }
  let(:hidden_inbox) { baileys_inbox }
  let(:group_contact) { create(:contact, account: account, identifier: ['120363000000000077', 'g.us'].join('@'), group_type: :group, name: 'Equipe') }
  let(:participant) { create(:contact, account: account, phone_number: '+5511988887777') }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    allow(Contacts::SyncGroupJob).to receive(:perform_later)
    # Built on today's schema, before it is taken back.
    [owner_inbox, reply_inbox, hidden_inbox, group_contact, participant]
  end

  after { [ContactInbox, Inbox, Conversation, Message].each(&:reset_column_information) }

  def baileys_inbox
    create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(direction) }
    [ContactInbox, Inbox].each(&:reset_column_information)
  end

  # A row as the owner-model release wrote it, past the model, which no longer knows `group_role`.
  def membership(inbox, role:, left_at: nil)
    roles = { hidden: 0, owner: 1, reply: 2 }
    ContactInbox.connection.select_value(<<~SQL.squish)
      INSERT INTO contact_inboxes (contact_id, inbox_id, source_id, group_role, group_left_at, created_at, updated_at)
      VALUES (#{group_contact.id}, #{inbox.id}, '120363000000000077', #{roles.fetch(role)},
              #{left_at ? ContactInbox.connection.quote(left_at) : 'NULL'}, NOW(), NOW())
      RETURNING id
    SQL
  end

  # The restore runs before the migration that creates the replica move's table (#1134), so it does
  # not move the groups to replicas. Today's schema already has that table, so the spec says so.
  def upgrade
    migrate(:up)
    require Rails.root.join('db/migrate/20261208120347_restore_whatsapp_groups_after_upgrade.rb')
    allow(WhatsappGroupReplicaMigration).to receive(:ready?).and_return(false)
    ActiveRecord::Migration.suppress_messages { RestoreWhatsappGroupsAfterUpgrade.new.migrate(:up) }
  ensure
    allow(WhatsappGroupReplicaMigration).to receive(:ready?).and_call_original
  end

  # Rows as the owner-model release wrote them, created with today's code on that release's schema.
  # Today's conversation broadcast adds the group reply notice (Whatsapp::Groups::ReplyNotice), which
  # reads `group_enabled`, a column that schema does not have and that release never computed, so it
  # is left out while they are written. The migrations create no conversation before the column
  # exists, so this only concerns how the spec builds the old data. Nor is a conversation of that
  # release a replica, which today's code asks of the system inbox that schema does not have yet.
  def on_old_schema
    allow(Whatsapp::Groups::ReplyNotice).to receive(:reason_for).and_return(nil)
    allow(Whatsapp::Groups::Replicas).to receive(:conversation?).and_return(false)
    yield
  ensure
    allow(Whatsapp::Groups::ReplyNotice).to receive(:reason_for).and_call_original
    allow(Whatsapp::Groups::Replicas).to receive(:conversation?).and_call_original
  end

  it 'keeps a group on where it was owned or answered, moves its history and leaves the rest off' do
    migrate(:down)
    owner_row = membership(owner_inbox, role: :owner)
    reply_row = membership(reply_inbox, role: :reply)
    hidden_row = membership(hidden_inbox, role: :hidden)
    [ContactInbox, Conversation].each(&:reset_column_information)
    on_old_schema do
      owner_thread = create(:conversation, account: account, inbox: owner_inbox, contact: group_contact, contact_inbox_id: owner_row,
                                           group_type: :group)
      create(:message, account: account, inbox: owner_inbox, conversation: owner_thread, source_id: 'WA-1', sender: participant)
    end

    upgrade

    expect(ContactInbox.find(owner_row)).to be_group_enabled
    expect(ContactInbox.find(reply_row)).to be_group_enabled
    expect(ContactInbox.find(hidden_row)).not_to be_group_enabled
    system_inbox = Whatsapp::Groups::SystemInbox.find(account)
    # The restore's job then moves the group to its replicas (#1134), keeping the system conversation.
    expect(group_contact.conversations.group_type_group.pluck(:inbox_id))
      .to contain_exactly(system_inbox.id, owner_inbox.id, reply_inbox.id)
    expect(Message.where(source_id: 'WA-1').pluck(:inbox_id)).to include(system_inbox.id)
  end

  it 'keeps a group on in each inbox of the model before owners that holds its conversation, unless the number left' do
    migrate(:down)
    kept_row = membership(owner_inbox, role: :hidden)
    left_row = membership(reply_inbox, role: :hidden, left_at: 1.day.ago)
    [ContactInbox, Conversation].each(&:reset_column_information)
    on_old_schema do
      create(:conversation, account: account, inbox: owner_inbox, contact: group_contact, contact_inbox_id: kept_row, group_type: :group)
      create(:conversation, account: account, inbox: reply_inbox, contact: group_contact, contact_inbox_id: left_row, group_type: :group)
    end

    upgrade

    expect(ContactInbox.find(kept_row)).to be_group_enabled
    expect(ContactInbox.find(left_row)).not_to be_group_enabled
  end

  it 'leaves every group off in an installation that never used them' do
    migrate(:down)
    row = membership(owner_inbox, role: :hidden)

    upgrade

    expect(ContactInbox.find(row)).not_to be_group_enabled
    expect(Whatsapp::Groups::SystemInbox.find(account)).to be_nil
  end
end
