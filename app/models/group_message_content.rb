# == Schema Information
#
# Table name: group_message_contents
#
#  id                        :bigint           not null, primary key
#  content                   :text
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
