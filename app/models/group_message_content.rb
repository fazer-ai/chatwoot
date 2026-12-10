# == Schema Information
#
# Table name: group_message_contents
#
#  id                        :bigint           not null, primary key
#  content                   :text
#  content_attributes        :json
#  processed_message_content :text
#  source_id                 :string           not null
#  created_at                :datetime         not null
#  updated_at                :datetime         not null
#  account_id                :bigint           not null
#  attachments_message_id    :bigint
#  group_contact_id          :bigint           not null
#
# Indexes
#
#  index_group_message_contents_on_account_id                    (account_id)
#  index_group_message_contents_on_content                       (content) USING gin
#  index_group_message_contents_on_group_contact_id_and_source_id  (group_contact_id,source_id) UNIQUE
#

# What a WhatsApp group message is, stored once for every replica that received it (#1128): its
# text, the attributes that describe it and, through the replica row named by
# `attachments_message_id`, its file. Every replica's row points here
# (`messages.group_message_content_id`) and reads it through MessageGroupContent.
#
# It goes with its last row: deleting a replica's row hands the file to another row that still
# points here, and deleting the last one removes this record and, with that row, the file.
class GroupMessageContent < ApplicationRecord
  belongs_to :account
  belongs_to :group_contact, class_name: 'Contact'
  has_many :messages, dependent: :nullify, inverse_of: :group_message_content

  # The row whose attachments are the file of every row that points here.
  def attachments_message
    return if attachments_message_id.nil?

    @attachments_message = nil if @attachments_message&.id != attachments_message_id
    @attachments_message ||= Message.find_by(id: attachments_message_id)
  end

  # The record for this group message, created by the first replica to store it. Concurrent
  # deliveries of the same message through two inboxes race on the unique index, and the loser reads
  # the winner's record.
  def self.for!(group_contact:, source_id:, attributes:)
    find_by(group_contact_id: group_contact.id, source_id: source_id) ||
      create!(account_id: group_contact.account_id, group_contact_id: group_contact.id, source_id: source_id, **attributes)
  rescue ActiveRecord::RecordNotUnique
    find_by!(group_contact_id: group_contact.id, source_id: source_id)
  end
end
