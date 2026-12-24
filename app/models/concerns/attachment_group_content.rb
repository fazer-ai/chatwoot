# A file attached to a WhatsApp group replica's row is the file of every replica of that message
# (MessageGroupContent): the first row to get one holds it, the other rows are told of it, and a second
# copy, fetched through another inbox at the same time, is removed as soon as it is written.
module AttachmentGroupContent
  extend ActiveSupport::Concern

  included do
    # The row whose own save announces the change being made to the file, when it is not the one that stores
    # it (Whatsapp::Session::Inbound::MediaAttachment.replace).
    attr_accessor :changed_through

    after_create_commit :claim_group_file, if: -> { message&.group_shared? }
    after_update_commit :announce_group_file_change, if: -> { saved_change_to_meta? && message&.group_shared? }
  end

  class_methods do
    # The files the messages of these conversations show, a group's shared ones included (#1188). A shared
    # file is stored on one replica's row, which may be in a conversation the reader cannot open, so
    # `message_id` is read as the row of the conversations given: nothing else is reachable from the result.
    # Each file comes once. With several of a group's replicas at hand, a reply comes with the message the
    # account sent, as in the consolidated view, not with its echo in another inbox.
    def shown_in(conversations)
      columns = (column_names - ['message_id']).map { |name| "files.#{connection.quote_column_name(name)}" }.join(', ')
      from(<<~SQL.squish).readonly
        (SELECT DISTINCT ON (files.id) #{columns}, shown.id AS message_id
         FROM (#{own_files_sql(conversations)} UNION ALL #{shared_files_sql(conversations)}) AS pairs
         INNER JOIN attachments files ON files.id = pairs.file_id
         INNER JOIN messages shown ON shown.id = pairs.shown_id
         ORDER BY files.id, (shown.message_type = #{Message.message_types[:incoming]}), shown.id
        ) attachments
      SQL
    end

    private

    def own_files_sql(conversations)
      unscoped.joins(:message).where(messages: { conversation_id: conversations.select(:id) })
              .select('attachments.id AS file_id, messages.id AS shown_id').to_sql
    end

    def shared_files_sql(conversations)
      Message.unscoped.where(conversation_id: conversations.where(group_type: :group).select(:id))
             .joins(:group_message_content)
             .joins('INNER JOIN attachments ON attachments.message_id = group_message_contents.attachments_message_id')
             .select('attachments.id AS file_id, messages.id AS shown_id').to_sql
    end
  end

  private

  # A transcription, or the HD file in place of the standard one. The row the change was made through is
  # announced by whoever made it. No conversation
  # card shows it, and refreshing one scrolls the open conversation to its end.
  def announce_group_file_change
    GroupMessageContent.locked_rows(message.group_message_content_id, except: (changed_through || message).id).each(&:announce_group_file_change)
  end

  def claim_group_file
    return message.show_group_file if message.claim_group_file!

    destroy!
    # This row was announced with the copy that has just gone.
    Message.find(message_id).announce_group_file
  end
end
