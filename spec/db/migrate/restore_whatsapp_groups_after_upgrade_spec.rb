require 'rails_helper'
require Rails.root.join('db/migrate/20261208120347_restore_whatsapp_groups_after_upgrade.rb')

# An upgrade from a release before the system inbox (.156.1, .177.1) runs this restore before
# CreateGroupMessageContents, in the same db:migrate, and the restore is today's code, which reads
# `messages.group_message_content_id` (#1146). The schema is taken back to before that migration.
RSpec.describe RestoreWhatsappGroupsAfterUpgrade do
  let(:account) { create(:account) }
  let(:inbox) { create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox }
  let(:group_contact) { create(:contact, account: account, identifier: ['120363000000000146', 'g.us'].join('@'), group_type: :group, name: 'Equipe') }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:connection) { ActiveRecord::Base.connection }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    allow(Contacts::SyncGroupJob).to receive(:perform_later)
    # The restore runs before the migration that creates the replica move's table (#1134).
    allow(WhatsappGroupReplicaMigration).to receive(:ready?).and_return(false)
  end

  after { [Message, GroupMessageContent, Inbox, ContactInbox, Conversation].each(&:reset_column_information) }

  # A group whose conversation in a real inbox holds only a private note, as a release before the
  # system inbox left it: the restore turns it on as a replica, which reads the shared contents.
  def legacy_group_with_a_note
    row = create(:contact_inbox, contact: group_contact, inbox: inbox, source_id: '120363000000000146')
    allow(Whatsapp::Groups::Replicas).to receive(:conversation?).and_return(false)
    thread = create(:conversation, account: account, inbox: inbox, contact: group_contact, contact_inbox: row, group_type: :group)
    create(:message, account: account, inbox: inbox, conversation: thread, message_type: :outgoing, private: true, sender: admin, content: 'nota')
    allow(Whatsapp::Groups::Replicas).to receive(:conversation?).and_call_original
    row
  end

  def back_to_before_group_message_contents
    connection.remove_index :messages, name: 'index_messages_on_group_message_content_id'
    connection.remove_column :messages, :group_message_content_id
    connection.drop_table :group_message_contents
    [Message, GroupMessageContent].each(&:reset_column_information)
  end

  it 'restores the groups when the shared contents do not exist yet, creating their table and column' do
    row = legacy_group_with_a_note
    back_to_before_group_message_contents

    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) }

    expect(connection.column_exists?(:messages, :group_message_content_id)).to be(true)
    expect(connection.table_exists?(:group_message_contents)).to be(true)
    expect(row.reload).to be_group_enabled
    expect(Message.where(conversation_id: group_contact.conversations.select(:id), private: true).pluck(:content)).to eq(['nota'])
  end
end
