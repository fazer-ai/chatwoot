# Lets a member inbox of a WhatsApp group also send in it, or takes that away (#1027). A reply
# inbox files nothing, like a hidden one: the group's conversation stays in its owner, and agents
# pick the reply inbox there to send through its number (Whatsapp::Groups::SendAs).
#
# Under the group contact's row lock, which owner changes and hiding also take, so a role set
# here never lands on a row another request just made the owner or hid.
class Whatsapp::Groups::ReplyRole
  class NotAllowed < StandardError; end

  def initialize(contact_inbox:)
    @contact_inbox = contact_inbox
  end

  # Not for the owner, which already sends, nor for a number that left the group or an inbox
  # whose provider cannot send as another member (Whatsapp::Groups::SendAs.sends_as?).
  def enable!
    @contact_inbox.contact.with_lock do
      @contact_inbox.reload
      raise NotAllowed if @contact_inbox.group_owner? || @contact_inbox.group_left?
      raise NotAllowed unless Whatsapp::Groups::SendAs.sends_as?(@contact_inbox.inbox)

      @contact_inbox.update!(group_role: :reply)
    end
  end

  def disable!
    @contact_inbox.contact.with_lock do
      @contact_inbox.reload
      @contact_inbox.update!(group_role: :hidden) if @contact_inbox.group_reply?
    end
  end
end
