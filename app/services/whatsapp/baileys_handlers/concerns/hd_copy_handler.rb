# A photo or video sent in HD reaches a linked device twice: the standard copy first, then the
# HD copy under an id of its own, wrapped in associatedChildMessage and pointing back at the
# standard one through messageContextInfo.messageAssociation. The phone shows one message, so
# the HD copy takes the place of the standard file instead of becoming a second bubble.
#
# An album item is wrapped and associated the same way, with MEDIA_ALBUM as the type, and is a
# message of its own. Only the dual-upload types name a copy.
#
# The two copies are two webhooks, and their jobs can run in either order (two workers picking
# up a backlog start them together). An HD copy that finds no standard message waits for it the
# way a job waits for a busy chat, by retrying, and only after WAIT_FOR_STANDARD_COPY without
# one is it filed as a message of its own, leaving a note under the standard copy's id so a
# standard copy that turns up even later is recognized and not filed beside it.
module Whatsapp::BaileysHandlers::Concerns::HdCopyHandler # rubocop:disable Metrics/ModuleLength
  extend ActiveSupport::Concern

  # Matched on the name, since protobufjs writes the enum by name and WhatsApp keeps adding
  # variants (HEVC, AV1, ORIGINAL...). The numbers are the same variants for a payload that
  # kept the enum as a number.
  DUAL_UPLOAD_ASSOCIATION = /_DUAL_UPLOAD\z/
  DUAL_UPLOAD_ASSOCIATION_NUMBERS = [5, 10, 19, 21, 22, 23, 24].freeze
  HD_SOURCE_ID = 'hd_source_id'.freeze
  # The standard copy is sent before the HD one, so it is normally stored already, or a job
  # behind. Three retries of the job (15s apart) cover a backlog and a slow download, and a
  # standard copy that has not shown up by then was lost.
  WAIT_FOR_STANDARD_COPY = 45.seconds
  # A standard copy still being processed (a long video downloading) is waited for longer,
  # up to this, so a slow download does not split the pair. The bound covers a worker killed
  # mid-processing, whose marker outlives it.
  WAIT_FOR_STANDARD_COPY_IN_PROGRESS = 5.minutes
  HD_COPY_FIRST_SEEN_KEY = 'BAILEYS_HD_COPY_FIRST_SEEN::%<inbox_id>s::%<source_id>s'.freeze
  # Receipts, edits and revokes keep coming under the id of the copy that was not filed, and
  # this points them at the row that holds the message.
  HD_COPY_MERGED_KEY = 'BAILEYS_HD_COPY_MERGED::%<inbox_id>s::%<source_id>s'.freeze
  HD_COPY_MERGED_TTL = 30.days
  HD_COPY_FILED_ALONE_KEY = 'BAILEYS_HD_COPY_FILED_ALONE::%<inbox_id>s::%<source_id>s'.freeze

  private

  # True when this message is one copy of an HD pair whose other copy already holds the
  # message, so there is nothing left to file. Raises Locks::Busy, which retries the job, while
  # the standard copy of an HD copy may still be on its way.
  def settled_as_hd_copy_pair?
    parent_id = dual_upload_parent_id
    return standard_copy_of_hd_copy_filed_alone? if parent_id.blank?

    standard = inbox.messages.find_by(source_id: parent_id)
    return merge_into_standard_message(standard) if standard

    raise Whatsapp::Session::Inbound::Locks::Busy, "HD copy #{raw_message_id} waits for #{parent_id}" if waiting_for_standard_copy?(parent_id)

    Redis::Alfred.set(hd_copy_filed_alone_key(parent_id), raw_message_id, ex: HD_COPY_MERGED_TTL)
    false
  end

  # A standard copy arriving after its HD copy gave up waiting and was filed: the HD row is
  # the message, and later events under the standard id are pointed at it. When the HD
  # download had failed, the standard file is what the row gets.
  def standard_copy_of_hd_copy_filed_alone?
    return false unless should_attach_media?

    hd_copy_id = Redis::Alfred.get(hd_copy_filed_alone_key(raw_message_id))
    return false if hd_copy_id.blank?

    hd_copy = inbox.messages.find_by(source_id: hd_copy_id)
    return waiting_for_lone_hd_copy(hd_copy_id) if hd_copy.nil?

    mark_hd_copy_merged(hd_copy)
    give_missing_file(hd_copy)
    true
  end

  # The lone HD copy leaves its note before downloading its own file, so during a long video
  # download the note is there and the row is not. Its job holds the processing marker meanwhile,
  # and the standard copy waits on it the way the HD copy waits on the standard one, for as long.
  # Without the marker the HD copy stopped short of a row, and the standard copy is filed.
  def waiting_for_lone_hd_copy(hd_copy_id)
    if message_in_progress?(hd_copy_id) && seconds_since_first_seen < WAIT_FOR_STANDARD_COPY_IN_PROGRESS.to_i
      raise Whatsapp::Session::Inbound::Locks::Busy, "standard copy #{raw_message_id} waits for HD copy #{hd_copy_id}"
    end

    false
  end

  def give_missing_file(message)
    return if message.deleted? || message.attachments.exists?

    blob = upload_blob
    return if blob.nil?

    message.with_lock do
      next if message.deleted? || message.attachments.exists?

      message.attachments.create!(account_id: message.account_id, file_type: file_content_type, file: blob)
      message.update!(is_unsupported: false)
    end
  end

  def hd_copy_filed_alone_key(standard_id)
    format(HD_COPY_FILED_ALONE_KEY, inbox_id: inbox.id, source_id: standard_id)
  end

  def mark_hd_copy_merged(message)
    Redis::Alfred.set(format(HD_COPY_MERGED_KEY, inbox_id: inbox.id, source_id: raw_message_id), message.id, ex: HD_COPY_MERGED_TTL)
  end

  # The message an event under the id of an unfiled copy is about, or nil.
  def find_hd_pair_message(source_id)
    return if source_id.blank?

    message_id = Redis::Alfred.get(format(HD_COPY_MERGED_KEY, inbox_id: inbox.id, source_id: source_id))
    return if message_id.blank?

    @message = inbox.messages.find_by(id: message_id)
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

  # Whether an HD copy still waits for its standard copy.
  def waiting_for_standard_copy?(standard_id)
    waited = seconds_since_first_seen
    return true if waited < WAIT_FOR_STANDARD_COPY.to_i

    waited < WAIT_FOR_STANDARD_COPY_IN_PROGRESS.to_i && message_in_progress?(standard_id)
  end

  # Counted from the first time this copy was seen, which a retry of the same job, or a
  # redelivery of the same webhook, finds already written.
  def seconds_since_first_seen
    key = format(HD_COPY_FIRST_SEEN_KEY, inbox_id: inbox.id, source_id: raw_message_id)
    now = Time.current.to_i
    Redis::Alfred.set(key, now, nx: true, ex: 1.day)
    now - Redis::Alfred.get(key).to_i
  end

  # The marker the other copy's own job holds while it downloads and files it.
  def message_in_progress?(source_id)
    Redis::Alfred.exists?(format(Redis::RedisKeys::MESSAGE_SOURCE_KEY, id: "#{inbox.id}_#{source_id}"))
  end

  # Always answers true: the HD copy belongs to this row whether or not its file made it in.
  def merge_into_standard_message(standard)
    mark_hd_copy_merged(standard)
    return true if hd_copy_already_merged?(standard)

    # Uploaded before the row is touched: a storage failure then leaves the standard file in
    # place and the HD copy free to be retried.
    blob = upload_blob
    return true if blob.nil?

    standard.with_lock do
      # Read again under the row lock: an agent deleting the message while the HD file was
      # downloading must not get the file back on a message they removed.
      replace_standard_file(standard, blob) unless hd_copy_already_merged?(standard)
    end
    true
  end

  # A deleted message keeps no file, and a redelivered HD copy is one already in place.
  def hd_copy_already_merged?(standard)
    standard.deleted? || standard.content_attributes[HD_SOURCE_ID] == raw_message_id
  end

  # The file of the message being handled, stored, or nil when it could not be downloaded:
  # the row then keeps what it has.
  def upload_blob
    ActiveStorage::Blob.create_and_upload!(io: download_attachment_file, filename: build_attachment_filename, content_type: message_mimetype)
  rescue Down::Error => e
    Rails.logger.error "Failed to download the file of #{raw_message_id} for its HD pair: #{e.message}"
    nil
  end

  def replace_standard_file(standard, file)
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
  end
end
