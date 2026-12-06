# A photo or video sent in HD reaches a linked device twice: the standard copy first, then the
# HD copy under an id of its own, wrapped in associatedChildMessage and pointing back at the
# standard one through messageContextInfo.messageAssociation. The phone shows one message, so
# the HD copy takes the place of the standard file instead of becoming a second bubble.
#
# An album item is wrapped and associated the same way, with MEDIA_ALBUM as the type, and is a
# message of its own. Only the dual-upload types name a copy.
#
# The two copies are two webhooks, and their jobs can run in either order (two workers picking
# up a backlog start them together). Whichever comes second finds the first under the chat lock
# and the result is the same row: the standard copy's id, holding the HD file.
module Whatsapp::BaileysHandlers::Concerns::HdCopyHandler
  extend ActiveSupport::Concern

  # Matched on the name, since protobufjs writes the enum by name and WhatsApp keeps adding
  # variants (HEVC, AV1, ORIGINAL...). The numbers are the same variants for a payload that
  # kept the enum as a number.
  DUAL_UPLOAD_ASSOCIATION = /_DUAL_UPLOAD\z/
  DUAL_UPLOAD_ASSOCIATION_NUMBERS = [5, 10, 19, 21, 22, 23, 24].freeze
  HD_SOURCE_ID = 'hd_source_id'.freeze
  # Set when an HD copy is filed before its standard copy, keyed by the standard copy's id and
  # holding the HD copy's, so the standard copy finds it with one read instead of a scan.
  HD_COPY_FILED_FIRST_KEY = 'BAILEYS_HD_COPY_FILED_FIRST::%<inbox_id>s::%<source_id>s'.freeze

  private

  # True when this message was one half of an HD pair and the pair now lives in the row it
  # already had, so there is nothing left to file.
  def settled_as_hd_copy_pair?
    merge_hd_copy_into_standard_message || adopt_hd_copy_filed_first
  end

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
  # One that finds no standard copy leaves a note for it (adopt_hd_copy_filed_first).
  def merge_hd_copy_into_standard_message
    parent_id = dual_upload_parent_id
    return false if parent_id.blank?

    standard = inbox.messages.find_by(source_id: parent_id)
    if standard.nil?
      Redis::Alfred.set(hd_copy_filed_first_key(parent_id), raw_message_id, ex: 1.day)
      return false
    end

    replace_standard_file(standard)
    true
  end

  # The standard copy arriving after its HD copy was filed: the HD row takes the standard id,
  # which is the one replies and reactions point at, and nothing new is filed.
  def adopt_hd_copy_filed_first
    return false unless should_attach_media?

    key = hd_copy_filed_first_key(raw_message_id)
    hd_copy_id = Redis::Alfred.get(key)
    return false if hd_copy_id.blank?

    hd_copy = inbox.messages.find_by(source_id: hd_copy_id)
    Redis::Alfred.delete(key)
    return false if hd_copy.nil?

    hd_copy.update!(source_id: raw_message_id, content_attributes: hd_copy.content_attributes.merge(HD_SOURCE_ID => hd_copy_id))
    true
  end

  def hd_copy_filed_first_key(standard_id)
    format(HD_COPY_FILED_FIRST_KEY, inbox_id: inbox.id, source_id: standard_id)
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
