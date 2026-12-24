# A photo or video sent in HD arrives as two messages, each with its own id and file: the
# standard copy, and the HD copy, whose `association` names the standard one. WhatsApp shows
# one message, so whichever copy arrives second joins the row the first one wrote. The row
# shows the file it has, and the HD one when both came.
#
# Only in a 1:1 chat. A group's messages and an imported history file every copy as a
# message of its own.
class Whatsapp::Session::Inbound::HdPair
  # On a row the HD copy wrote: the id of its standard copy.
  PARENT_ID = 'hd_parent_id'.freeze
  # The HD copy whose file the row holds. Absent while the row has no file, or the standard one.
  HD_SOURCE_ID = 'hd_source_id'.freeze
  # What the file of the copy with no row of its own was, by that copy's id, for a copy
  # published without its file. MediaDownloadFailed reads it to ask for the file again.
  PENDING_MEDIA = 'hd_pair_pending_media'.freeze

  # The id with no row of its own, pointing at the source id of the row that holds the message.
  # Receipts, edits, revokes, reactions and quotes go on naming either one.
  KEPT_KEY = 'WHATSAPP::HD_PAIR::%<inbox_id>s::%<source_id>s'.freeze
  # The other way: the ids that joined the row, for a deletion that has to reach every copy, and
  # which ids it already took back on WhatsApp. Off the row, whose content_attributes a deletion
  # wipes before its command goes out.
  COPIES_KEY = 'WHATSAPP::HD_PAIR_COPIES::%<inbox_id>s::%<source_id>s'.freeze
  JOINED = 'joined'.freeze
  REVOKED = 'revoked'.freeze
  TTL = 30.days

  # The source id to look a message up by. A stored row always answers for its own id.
  def self.surviving_id(inbox, source_id)
    return source_id if source_id.blank?

    surviving_ids(inbox, [source_id]).first
  end

  def self.surviving_ids(inbox, source_ids)
    return source_ids if source_ids.empty?

    keys = source_ids.map { |source_id| kept_key(inbox, source_id) }
    kept = source_ids.zip(Redis::Alfred.with { |redis| redis.mget(*keys) }).to_h.compact
    return source_ids if kept.empty?

    stored = inbox.messages.where(source_id: kept.keys).pluck(:source_id)
    source_ids.map { |source_id| stored.include?(source_id) ? source_id : kept.fetch(source_id, source_id) }
  end

  def self.kept_key(inbox, source_id)
    format(KEPT_KEY, inbox_id: inbox.id, source_id: source_id)
  end

  # The ids WhatsApp knows the message of this row by and still shows, the row's own first.
  def self.unrevoked_ids(inbox, source_id)
    copies = Redis::Alfred.with { |redis| redis.hgetall(copies_key(inbox, source_id)) }
    [source_id, *copies.keys].reject { |copy_id| copies[copy_id] == REVOKED }
  end

  def self.record_revoked(inbox, source_id, copy_id)
    key = copies_key(inbox, source_id)
    Redis::Alfred.with { |redis| redis.hset(key, copy_id, REVOKED) }
    Redis::Alfred.expire(key, TTL)
  end

  def self.copies_key(inbox, source_id)
    format(COPIES_KEY, inbox_id: inbox.id, source_id: source_id)
  end

  # Whether `copy_id` is an HD copy of the message in this row, rather than its standard copy
  # or a message that has only one.
  def self.hd_copy?(row, copy_id)
    copy_id != (row.content_attributes.to_h[PARENT_ID].presence || row.source_id)
  end

  # Whether the row has nothing to gain from the file of `copy_id`: the HD file takes the place
  # of the standard one, and the standard one only fills a row with no file.
  def self.settled?(row, copy_id)
    return true if row.deleted?
    return row.attachments.any? unless hd_copy?(row, copy_id)

    row.content_attributes.to_h[HD_SOURCE_ID] == copy_id
  end

  # `contact` is the other side of the 1:1 chat the message arrived in.
  def initialize(inbox:, message:, contact:)
    @inbox = inbox
    @message = message
    @contact = contact
  end

  # Joins the message to the row that already holds its other copy, and returns that row. Nil
  # when the message is to be written as one of its own.
  def join
    return unless photo_or_video?

    row = other_copy
    return expect_standard_copy if row.nil?
    return unless same_sender?(row)

    point_to(row.source_id, from: message.id)
    settle_into(row)
  end

  # The same for a message of a history slice, but only when this copy is already known to belong
  # to a row: it has none of its own, so the import would otherwise file it as a message it lacks.
  def rejoin
    return unless photo_or_video?

    row = row_kept_for(message.id)
    settle_into(row) if row.present? && same_sender?(row)
  end

  # Left before the HD copy's own row is written, so a failure in between cannot leave a row the
  # standard copy will not find.
  def expect_standard_copy
    point_to(message.id, from: message.association.parent_id) if message.hd_copy?
    nil
  end

  private

  attr_reader :inbox, :message, :contact

  def photo_or_video?
    message.content&.wire_type == 'media' && %w[image video].include?(message.content.kind)
  end

  # The standard copy of an HD copy is found by the id the HD copy names, or by the row another
  # HD copy of it wrote. The other way round, only the pointer that HD copy left can tell.
  def other_copy
    row_kept_for(message.hd_copy? ? message.association.parent_id : message.id)
  end

  def row_kept_for(source_id)
    kept = self.class.surviving_id(inbox, source_id)
    inbox.messages.find_by(source_id: kept) unless kept == message.id
  end

  def settle_into(row)
    record_joined(row)
    complete(row) unless message.hd_copy?
    request_file(row)
    row
  end

  def point_to(source_id, from:)
    Redis::Alfred.set(self.class.kept_key(inbox, from), source_id, ex: TTL)
  end

  # A row an agent deleted before this copy arrived was taken back on WhatsApp without it. Whether
  # the copy still has to be is asked of what was revoked, not of whether it joined before: Redis can
  # fail between the two, and then the event comes again with the copy already joined.
  def record_joined(row)
    key = self.class.copies_key(inbox, row.source_id)
    Redis::Alfred.with { |redis| redis.hsetnx(key, message.id, JOINED) }
    Redis::Alfred.expire(key, TTL)
    return unless row.outgoing? && row.reload.deleted?

    Messages::DeleteOnChannelJob.perform_later(row.id) if self.class.unrevoked_ids(inbox, row.source_id).include?(message.id)
  end

  # `parent_id` is whatever the sender's device wrote, so it must not reach a message of another
  # chat or of the other side of this one.
  def same_sender?(row)
    row.conversation.contact_id == contact.id && row.incoming? == message.incoming? && row.content_attributes.to_h['imported'].blank?
  end

  # What the standard copy says that the HD copy that arrived before it did not.
  def complete(row)
    row.with_lock do
      row.content = message.content.caption if row.content.blank? && !row.is_edited
      row.in_reply_to_external_id ||= self.class.surviving_id(inbox, message.quoted_id.presence)
      row.save! if row.changed?
    end
  end

  def request_file(row)
    return if self.class.settled?(row, message.id)
    return keep_description(row) if message.content.ref.blank?

    Whatsapp::Session::MediaFetchJob.perform_later(row, message.content.to_h, message.chat.to_h, inbox.id, message.id)
  end

  # Bookkeeping, so written without announcing an update nobody can see.
  def keep_description(row)
    row.with_lock do
      pending = row.content_attributes.to_h[PENDING_MEDIA].to_h.merge(message.id => message.content.to_h.except('thumbnail'))
      row.update_columns(content_attributes: row.content_attributes.merge(PENDING_MEDIA => pending)) # rubocop:disable Rails/SkipsModelValidations
    end
  end
end
