# A photo or video sent in HD reaches a linked device twice: the standard copy first, then the
# HD copy under an id of its own, wrapped in associatedChildMessage and pointing back at the
# standard one through messageContextInfo.messageAssociation. The phone shows one message, so
# the HD copy takes the place of the standard file instead of becoming a second bubble.
#
# An album item is wrapped and associated the same way, with MEDIA_ALBUM as the type, and is a
# message of its own; only the dual-upload types name a copy.
module Whatsapp::BaileysHandlers::Concerns::HdCopyHandler
  extend ActiveSupport::Concern

  # Matched on the name, since protobufjs writes the enum by name and WhatsApp keeps adding
  # variants (HEVC, AV1, ORIGINAL...). The numbers are the same variants for a payload that
  # kept the enum as a number.
  DUAL_UPLOAD_ASSOCIATION = /_DUAL_UPLOAD\z/
  DUAL_UPLOAD_ASSOCIATION_NUMBERS = [5, 10, 19, 21, 22, 23, 24].freeze
  HD_SOURCE_ID = 'hd_source_id'.freeze

  private

  # The id of the standard copy this message is the HD copy of, or nil when it is not one.
  def dual_upload_parent_id
    association = message_association
    return if association.blank? || !dual_upload_association?(association[:associationType])

    association.dig(:parentMessageKey, :id).presence
  end

  # The association rides on whichever layer WhatsApp put it, so every wrapper is looked at
  # on the way down, the same walk unwrap_message_content does.
  def message_association
    msg = @raw_message[:message] || {}
    6.times do
      association = msg.dig(:messageContextInfo, :messageAssociation)
      return association if association.present?

      wrapper_key = Whatsapp::BaileysHandlers::Helpers::MESSAGE_WRAPPER_KEYS.find { |key| msg.key?(key) }
      return if wrapper_key.nil?

      msg = msg.dig(wrapper_key, :message) || {}
    end
    nil
  end

  def dual_upload_association?(type)
    return DUAL_UPLOAD_ASSOCIATION_NUMBERS.include?(type) if type.is_a?(Integer)

    type.to_s.match?(DUAL_UPLOAD_ASSOCIATION)
  end

  # Puts the HD file on the standard message and answers true, or answers false when there is
  # no standard message to put it on, and the copy is then filed as a message of its own.
  #
  # Runs under the chat lock, which the standard copy holds until its row is saved, so a copy
  # arriving while the standard one is still downloading waits for it instead of missing it.
  def merge_hd_copy_into_standard_message
    parent_id = dual_upload_parent_id
    return false if parent_id.blank?

    standard = inbox.messages.find_by(source_id: parent_id)
    return false if standard.nil?

    replace_standard_file(standard)
    true
  end

  def replace_standard_file(standard)
    file = { io: download_attachment_file, filename: build_attachment_filename, content_type: message_mimetype }
    # A photo or video message holds one attachment, the standard file, or none when its own
    # download failed.
    attachment = standard.attachments.first
    if attachment
      attachment.file.attach(file)
    else
      standard.attachments.create!(account_id: standard.account_id, file_type: file_content_type, file: file)
      standard.is_unsupported = false
    end
    # Also what moves the row, so the dashboard and webhooks hear about the new file.
    standard.update!(content_attributes: standard.content_attributes.merge(HD_SOURCE_ID => raw_message_id))
  rescue Down::Error => e
    Rails.logger.error "Failed to download the HD copy #{raw_message_id} of message #{standard.source_id}: #{e.message}"
  end
end
