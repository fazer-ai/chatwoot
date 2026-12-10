# A file attached to a WhatsApp group replica's row is the file of every replica of that message
# (MessageGroupContent): the first row to get one holds it, and a second copy, fetched through
# another inbox at the same time, is removed as soon as it is written.
module AttachmentGroupContent
  extend ActiveSupport::Concern

  included do
    after_create_commit :claim_group_file, if: -> { message&.group_shared? }
  end

  private

  def claim_group_file
    destroy! unless message.claim_group_file!
  end
end
