# SendReplyJob for a message that names the number it leaves through (Whatsapp::Groups::SendAs),
# which every outgoing message in a WhatsApp group does. Its own class so that a worker that does
# not know about it, during a rolling deploy or after a rollback, cannot take the job and send it
# through the conversation's inbox: there it fails to load and is retried until a worker that
# knows the number picks it up.
class Whatsapp::Groups::SendAsReplyJob < SendReplyJob
  # The job a message's send goes through.
  def self.for(message)
    message.sent_via_inbox_id.present? ? self : SendReplyJob
  end
end
