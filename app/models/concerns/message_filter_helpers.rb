module MessageFilterHelpers
  extend ActiveSupport::Concern

  def reportable?
    incoming? || outgoing?
  end

  # Never from the WhatsApp groups system inbox, which nothing outside the app hears about (#1138).
  def webhook_sendable?
    (incoming? || outgoing? || template?) && !Whatsapp::Groups::SystemInbox.system?(inbox)
  end

  def slack_hook_sendable?
    (incoming? || outgoing? || template?) && !Whatsapp::Groups::SystemInbox.system?(inbox)
  end

  def notifiable?
    (incoming? || outgoing?) && !private?
  end

  def conversation_transcriptable?
    (incoming? || outgoing?) && !forwarded?
  end

  def email_reply_summarizable?
    incoming? || outgoing? || input_csat?
  end

  def instagram_story_mention?
    inbox.instagram? && try(:content_attributes)[:image_type] == 'story_mention'
  end
end
