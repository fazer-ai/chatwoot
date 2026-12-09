# The hidden inbox WhatsApp groups are kept in has no name (#1100): it is never shown, the whatsapp_groups_system
# column identifies it, and an empty name leaves nothing internal for code that prints a conversation's inbox name
# directly. Only system inboxes change.
class RenameWhatsappGroupsSystemInbox < ActiveRecord::Migration[7.2]
  OLD_NAME = 'Grupos do WhatsApp'.freeze

  def up
    system_inboxes.update_all(name: '', updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
  end

  def down
    system_inboxes.where(name: '').update_all(name: OLD_NAME, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
  end

  private

  def system_inboxes
    Inbox.where(whatsapp_groups_system: true)
  end
end
