# The stand-in Conversations::ShownInbox.for_everyone hands out: the account's name, no inbox.
class Conversations::ShownInbox::AccountNamed
  def initialize(account)
    @account = account
  end

  def id = nil
  def channel_type = nil
  def name = @account.name
  def sanitized_name = name
  def sanitized_business_name = name
  def whatsapp_groups_system? = false
  def to_drop = InboxDrop.new(self)
end
