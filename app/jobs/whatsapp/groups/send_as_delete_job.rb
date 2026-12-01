# Messages::DeleteOnChannelJob for a group reply sent as another member inbox
# (Whatsapp::Groups::SendAs), for the same reason as SendAsReplyJob: a worker that does not know
# about send-as would revoke through the conversation's own number, which cannot revoke it.
class Whatsapp::Groups::SendAsDeleteJob < Messages::DeleteOnChannelJob
  # The job a message's revoke goes through.
  def self.for(message)
    message.sent_via_inbox_id.present? ? self : Messages::DeleteOnChannelJob
  end
end
