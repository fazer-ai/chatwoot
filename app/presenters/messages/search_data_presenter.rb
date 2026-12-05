class Messages::SearchDataPresenter < SimpleDelegator
  def search_data
    {
      **searchable_content,
      **message_attributes,
      additional_attributes: additional_attributes_data,
      conversation: conversation_data
    }
  end

  private

  def searchable_content
    {
      content: content,
      attachments: attachment_data,
      content_attributes: content_attributes_data
    }
  end

  def message_attributes
    {
      id: id,
      account_id: account_id,
      # The inboxes the message's conversation is seen through: its own, and for a WhatsApp group
      # every inbox the group is on in (GroupAudience). A list, so the search's filter by the
      # agent's inboxes, or by one inbox, matches any of them. Indexed again when that changes
      # (Whatsapp::Groups::AudienceChange).
      inbox_id: conversation.audience_inbox_ids,
      conversation_id: conversation_id,
      message_type: message_type,
      private: private,
      created_at: created_at,
      source_id: source_id,
      sender_id: sender_id,
      sender_type: sender_type
    }
  end

  def attachment_data
    attachments.filter_map do |a|
      { transcribed_text: a.meta&.dig('transcribed_text') }
    end.presence
  end

  def content_attributes_data
    email_subject = content_attributes.dig(:email, :subject).presence ||
                    conversation.additional_attributes&.dig('mail_subject').presence
    return {} if email_subject.blank?

    { email: { subject: email_subject } }
  end

  def conversation_data
    { id: conversation.display_id }
  end

  def additional_attributes_data
    {
      automation_rule_id: content_attributes&.dig('automation_rule_id')
    }
  end
end

Messages::SearchDataPresenter.prepend_mod_with('Messages::SearchDataPresenter')
