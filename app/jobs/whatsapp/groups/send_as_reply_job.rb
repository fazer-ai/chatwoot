# SendReplyJob for a group reply sent as another member inbox (Whatsapp::Groups::SendAs). Its
# own class so that a worker that does not know about send-as, during a rolling deploy or after
# a rollback, cannot take the job and send it through the conversation's own number: there it
# fails to load and is retried until a worker that knows the sender picks it up.
class Whatsapp::Groups::SendAsReplyJob < SendReplyJob
  # The job a message's send goes through.
  def self.for(message)
    message.sent_via_inbox_id.present? ? self : SendReplyJob
  end
end
