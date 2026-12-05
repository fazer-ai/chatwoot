# Hands a WhatsApp group's conversation to another inbox the group is on in once its owner's
# number left the group (ContactInbox#mark_group_left!). A job of its own so the handler that saw
# the leave, which may hold the group's locks, is done before the move takes them.
class Whatsapp::Groups::HandOverJob < ApplicationJob
  queue_as :default

  def perform(group_contact)
    Whatsapp::Groups::Disable.hand_over(group_contact)
  end
end
