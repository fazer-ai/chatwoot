# Reindexes the messages of group conversations moved to another inbox, for advanced search
# (Whatsapp::Groups::OwnerChange).
#
# Queued from inside the move's transaction, so it can run before that commits: it waits until
# every conversation is in the inbox it was moved to, and gives up quietly when that never
# happens (the move rolled back, or a later move queued its own reindex).
class Whatsapp::Groups::ReindexJob < ApplicationJob
  class NotMovedYet < StandardError; end

  queue_as :low

  retry_on NotMovedYet, wait: 5.seconds, attempts: 6 do |job, _error|
    Rails.logger.info("[WHATSAPP GROUPS] reindex of conversations #{job.arguments.first} dropped: never found them moved")
  end
  retry_on StandardError, wait: :polynomially_longer, attempts: 5

  def perform(conversation_ids, inbox_id)
    return unless ChatwootApp.advanced_search_allowed? && Message.respond_to?(:reindex)

    moved = Conversation.where(id: conversation_ids, inbox_id: inbox_id).count
    raise NotMovedYet if moved < conversation_ids.size

    Message.where(conversation_id: conversation_ids).reindex(mode: :async)
  end
end
