# A photo or video sent in HD arrives as two messages, each with its own id and file: the
# standard copy, and the HD copy, whose `association` names the standard one. WhatsApp shows
# one message, so whichever copy arrives second joins the row the first one wrote. The row
# shows the file it has, and the HD one when both came.
#
# The same in a 1:1 chat and in a group's replica (Whatsapp::Groups::Replicas), whether each copy
# arrived live or in an imported history. Each inbox joins the copies its own number received, and the
# replicas of one group show the same file (GroupMessageContent.for_row!). A group still filed in the
# system inbox keeps every copy as a message of its own.
class Whatsapp::Session::Inbound::HdPair
  # On a row the HD copy wrote: the id of its standard copy.
  PARENT_ID = 'hd_parent_id'.freeze
  # On the attachment: the HD copy its file came with. Absent from the standard file. It goes with the
  # file, which a group's replicas hand from one row to another.
  HD_SOURCE_ID = 'hd_source_id'.freeze
  # What the file of the copy with no row of its own was, by that copy's id, for a copy
  # published without its file. MediaDownloadFailed reads it to ask for the file again.
  PENDING_MEDIA = 'hd_pair_pending_media'.freeze

  # The id with no row of its own, pointing at the source id of the row that holds the message.
  # Receipts, edits, revokes, reactions and quotes go on naming either one.
  KEPT_KEY = 'WHATSAPP::HD_PAIR::%<inbox_id>s::%<source_id>s'.freeze
  # A group's, apart from every other chat's: a sender names whatever parent id they like, and nothing
  # said in one chat may decide where an event of another one lands.
  GROUP_KEPT_KEY = 'WHATSAPP::GROUP_HD_PAIR::%<inbox_id>s::%<group>s::%<source_id>s'.freeze
  # The other way: the ids that joined the row, for a deletion that has to reach every copy, and
  # which ids it already took back on WhatsApp. Off the row, whose content_attributes a deletion
  # wipes before its command goes out.
  COPIES_KEY = 'WHATSAPP::HD_PAIR_COPIES::%<inbox_id>s::%<source_id>s'.freeze
  JOINED = 'joined'.freeze
  REVOKED = 'revoked'.freeze
  TTL = 30.days

  # The source id to look a message up by. A stored row always answers for its own id. `chat` is the
  # address the event came from, which only matters for a group.
  def self.surviving_id(inbox, source_id, chat: nil)
    return source_id if source_id.blank?

    surviving_ids(inbox, [source_id], chat: chat).first
  end

  def self.surviving_ids(inbox, source_ids, chat: nil)
    return source_ids if source_ids.empty?

    keys = source_ids.map { |source_id| kept_key(inbox, source_id, chat: chat) }
    kept = source_ids.zip(Redis::Alfred.with { |redis| redis.mget(*keys) }).to_h.compact
    return source_ids if kept.empty?

    stored = inbox.messages.where(source_id: kept.keys).pluck(:source_id)
    source_ids.map { |source_id| stored.include?(source_id) ? source_id : kept.fetch(source_id, source_id) }
  end

  def self.kept_key(inbox, source_id, chat: nil)
    return format(KEPT_KEY, inbox_id: inbox.id, source_id: source_id) unless chat&.group?

    format(GROUP_KEPT_KEY, inbox_id: inbox.id, group: chat.id, source_id: source_id)
  end

  # The ids of the rows a group's inboxes keep for this standard copy, when the HD one reached them first.
  # A conversation of an inbox being deleted may have lost its contact_inbox already.
  def self.kept_ids(standard_id, conversations)
    keys = conversations.joins(:contact_inbox).pluck(:inbox_id, 'contact_inboxes.source_id').map do |inbox_id, group|
      format(GROUP_KEPT_KEY, inbox_id: inbox_id, group: group, source_id: standard_id)
    end
    return [] if keys.empty?

    Redis::Alfred.with { |redis| redis.mget(*keys) }.compact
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

  # The id of the standard copy of the message in this row, which is the row's own for a message with
  # only one copy.
  def self.standard_id(row) = row.content_attributes.to_h[PARENT_ID].presence || row.source_id

  # Whether `copy_id` is an HD copy of the message in this row, rather than its standard copy
  # or a message that has only one.
  def self.hd_copy?(row, copy_id) = copy_id != standard_id(row)

  def self.hd_file?(attachment) = attachment.meta.to_h[HD_SOURCE_ID].present?

  # Whether the row has nothing to gain from the file of `copy_id`: the HD file takes the place
  # of the standard one, and the standard one only fills a row with no file. A message its sender
  # deleted keeps the file it was showing.
  def self.settled?(row, copy_id)
    return true if row.deleted?

    file = row.attachments.first
    return false if file.nil?

    !hd_copy?(row, copy_id) || row.deleted_by_contact.present? || file.meta.to_h[HD_SOURCE_ID] == copy_id
  end

  # Whether two rows were written by the same person: by the same number of the account, when both say
  # so, else by the same contact or the same address WhatsApp named. The rows can be in different
  # inboxes, where one number's message is outgoing in its own and incoming in the others.
  def self.same_author?(one, other)
    numbers = [one, other].map { |row| row.outgoing? ? row.inbox_id : row.content_attributes.to_h[Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR] }
    return numbers.uniq.one? if numbers.all?
    return true if one.sender.is_a?(::Contact) && one.sender == other.sender

    same_party?(*[one, other].map { |row| row.content_attributes.to_h['external_author'].to_h })
  end

  # Each namespace against itself: a LID and a phone with the same digits are different people.
  def self.same_party?(one, other)
    return true if one['lid'].present? && one['lid'].to_s == other['lid'].to_s

    phone = Whatsapp::Session::PhoneMatch.digits(one['phone'])
    phone.present? && Whatsapp::Session::PhoneMatch.variants(other['phone']).include?(phone)
  end

  # `contact` is who the chat is with: the other side of a 1:1 chat, or the group, and then `sender` is
  # the contact of the participant who wrote the message. `history` marks a message of an imported
  # history, whose file is asked for through the inbox's drain (Whatsapp::Session::HistoryMedia).
  def initialize(inbox:, message:, contact:, sender: nil, history: false)
    @inbox = inbox
    @message = message
    @contact = contact
    @sender = sender
    @history = history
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

  # Left before the HD copy's own row is written, so a failure in between cannot leave a row the
  # standard copy will not find. Another row already answering for the standard copy goes on doing it.
  def expect_standard_copy
    point_to(message.id, from: message.association.parent_id) if message.hd_copy? && other_copy.nil?
    nil
  end

  private

  attr_reader :inbox, :message, :contact, :sender, :history

  def photo_or_video?
    message.content&.wire_type == 'media' && %w[image video].include?(message.content.kind)
  end

  # The standard copy of an HD copy is found by the id the HD copy names, or by the row another
  # HD copy of it wrote. The other way round, only the pointer that HD copy left can tell.
  def other_copy
    row_kept_for(message.hd_copy? ? message.association.parent_id : message.id)
  end

  def row_kept_for(source_id)
    kept = self.class.surviving_id(inbox, source_id, chat: message.chat)
    inbox.messages.find_by(source_id: kept) unless kept == message.id
  end

  def settle_into(row)
    record_joined(row)
    complete(row) unless message.hd_copy?
    request_file(row)
    row
  end

  def point_to(source_id, from:)
    Redis::Alfred.set(self.class.kept_key(inbox, from, chat: message.chat), source_id, ex: TTL)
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
  # chat, of the other side of this one or, in a group, of another participant.
  def same_sender?(row)
    return false unless row.conversation.contact_id == contact.id && row.incoming? == message.incoming?

    !message.group? || row.outgoing? || same_participant?(row)
  end

  def same_participant?(row)
    return true if sender.present? && row.sender == sender

    self.class.same_party?(row.content_attributes.to_h['external_author'].to_h,
                           { 'phone' => message.sender&.phone, 'lid' => message.sender&.lid })
  end

  # What the standard copy says that the HD copy that arrived before it did not.
  def complete(row)
    row.with_lock do
      row.content = message.content.caption if row.content.blank? && !row.is_edited
      row.in_reply_to_external_id ||= self.class.surviving_id(inbox, message.quoted_id.presence, chat: message.chat)
      row.save! if row.changed?
    end
  end

  def request_file(row)
    return if self.class.settled?(row, message.id)
    return Whatsapp::Session::HistoryMediaCopies.await(row, message, inbox: inbox) if history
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
