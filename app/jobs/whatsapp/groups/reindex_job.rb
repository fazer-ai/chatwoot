# Reindexes the messages of group conversations moved to another inbox, for advanced search
# (Whatsapp::Groups::OwnerChange).
#
# Queued from inside the move's transaction, so it can run before that commits: it waits while
# a conversation is still in its old inbox, and gives up quietly when that never changes (the
# move rolled back, or a later move queued its own reindex). A conversation deleted meanwhile
# has nothing left to index and does not hold the others back.
class Whatsapp::Groups::ReindexJob < ApplicationJob
  class NotMovedYet < StandardError; end

  queue_as :low

  # Declared first because Active Job tries handlers last to first: the specific one below wins.
  retry_on StandardError, wait: :polynomially_longer, attempts: 5
  retry_on NotMovedYet, wait: 5.seconds, attempts: 6 do |job, _error|
    Rails.logger.info("[WHATSAPP GROUPS] reindex of conversations #{job.arguments.first} dropped: never found them moved")
  end

  def perform(conversation_ids, inbox_id)
    return unless ChatwootApp.advanced_search_allowed? && Message.respond_to?(:reindex)

    surviving = Conversation.where(id: conversation_ids)
    raise NotMovedYet if surviving.where.not(inbox_id: inbox_id).exists?
    return if surviving.none?

    Message.where(conversation_id: surviving.select(:id)).reindex(mode: :async)
  end
end
