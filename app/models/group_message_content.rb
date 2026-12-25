# == Schema Information
#
# Table name: group_message_contents
#
#  id                        :bigint           not null, primary key
#  content                   :text
#  edited_at                 :bigint
#  previous_content          :text
#  processed_message_content :text
#  created_at                :datetime         not null
#  updated_at                :datetime         not null
#  account_id                :bigint           not null
#  attachments_message_id    :bigint
#  group_contact_id          :bigint           not null
#  source_id                 :string           not null
#
# Indexes
#
#  index_group_message_contents_on_account_id                      (account_id)
#  index_group_message_contents_on_content                         (content) USING gin
#  index_group_message_contents_on_group_contact_id_and_source_id  (group_contact_id,source_id) UNIQUE
#

# What a WhatsApp group message says, stored once for every replica that received it (#1128): its
# text and, through the replica row named by `attachments_message_id`, its file. The attributes stay
# on each row, where every query that reads them looks. Every replica's row points here
# (`messages.group_message_content_id`) and reads it through MessageGroupContent.
#
# It goes with its last row: deleting a replica's row hands the file to another row that still
# points here, and deleting the last one removes this record and, with that row, the file.
class GroupMessageContent < ApplicationRecord
  belongs_to :account
  belongs_to :group_contact, class_name: 'Contact'
  has_many :messages, dependent: :nullify, inverse_of: :group_message_content
  # The row whose attachments are the file of every row that points here. An association, so a
  # thread's page preloads it (MessageFinder).
  belongs_to :attachments_message, class_name: 'Message', optional: true

  # The record for this group message, created by the first replica to store it, and locked until the
  # caller's transaction ends, so that a row joining it and a change being spread to its rows
  # (MessageGroupContent#spread_group_change) never miss each other, and the last row leaving it cannot
  # remove it meanwhile. Concurrent deliveries of the same message through two inboxes race on the
  # unique index, and the loser reads the winner's record. The insert runs in a savepoint: it runs
  # inside the message's save, and a failed statement would otherwise abort that whole transaction.
  def self.for!(group_contact:, source_id:, attributes:)
    key = { group_contact_id: group_contact.id, source_id: source_id }
    lock.find_by(key) || transaction(requires_new: true) { create!(account_id: group_contact.account_id, **key, **attributes) }
  rescue ActiveRecord::RecordNotUnique
    lock.find_by!(key)
  end

  # The record of the message in this row, a photo or video sent in HD included: whichever of its two
  # copies each inbox kept (Whatsapp::Session::Inbound::HdPair), its record is the standard copy's. The HD
  # copy names that one, and the name is only the sender's word, so it is taken when the same person wrote
  # what the record holds. Someone else's message found under its own id gets the record, and what had
  # claimed the id moves to a record of its own.
  def self.for_row!(row, group_contact:, attributes:)
    pair_id = Whatsapp::Session::Inbound::HdPair.standard_id(row)
    record = for!(group_contact: group_contact, source_id: pair_id, attributes: attributes)
    return record if record.previously_new_record? || record.message_of?(row)

    record.release_id! if pair_id == row.source_id
    for!(group_contact: group_contact, source_id: row.source_id, attributes: attributes)
  end

  # The same, without creating one or changing any.
  def self.find_for_row(row, group_contact:)
    by_id = ->(source_id) { find_by(group_contact_id: group_contact.id, source_id: source_id) }
    pair_id = Whatsapp::Session::Inbound::HdPair.standard_id(row)
    record = by_id.call(pair_id)
    return record if record.nil? || record.message_of?(row)

    by_id.call(row.source_id) unless pair_id == row.source_id
  end

  # Whether the record is of the message this row carries. The same WhatsApp id is the same message, and
  # so is the other copy of a photo sent in HD by the same person.
  def message_of?(row)
    return true if row.source_id == source_id && messages.exists?(source_id: source_id)

    holder = messages.order(:id).first
    holder.nil? || Whatsapp::Session::Inbound::HdPair.same_author?(holder, row)
  end

  # The rows here only named the id as their standard copy's. Their own can be taken by a row that was
  # stored without naming one.
  def release_id!
    own = messages.order(:id).first.source_id
    own = "#{own}:#{id}" if self.class.exists?(group_contact_id: group_contact_id, source_id: own)
    update!(source_id: own)
  end

  # The rows pointing at the record, but `except`, read under its lock.
  def self.locked_rows(id, except:)
    transaction { lock.find_by(id: id)&.messages&.where&.not(id: except).to_a }
  end

  # An edit always leaves the text before it (MessageGroupContent#group_edit_watermark).
  def edited? = edited_at.present? || !previous_content.nil?

  # What a row says about the message's edit.
  def edit_marks
    edited? ? { 'is_edited' => true, 'previous_content' => previous_content, 'edited_at' => edited_at }.compact : {}
  end

  # What the rows say about the message's revoke.
  def revoke_flags
    messages.reload.map { |row| row.content_attributes.to_h.slice(*MessageGroupContent::REVOKE_FLAGS).compact_blank }.reduce({}, :merge)
  end
end
