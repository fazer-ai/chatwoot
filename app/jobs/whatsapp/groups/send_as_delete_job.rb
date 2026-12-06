# Messages::DeleteOnChannelJob for a message that names the number it left through
# (Whatsapp::Groups::SendAs), for the same reason as SendAsReplyJob: a worker that does not know
# about it would revoke through the conversation's inbox, which cannot revoke it.
class Whatsapp::Groups::SendAsDeleteJob < Messages::DeleteOnChannelJob
  # The job a message's revoke goes through.
  def self.for(message)
    message.sent_via_inbox_id.present? ? self : Messages::DeleteOnChannelJob
  end
end
