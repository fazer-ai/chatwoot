# Reply-chase episodes of AutomationRulePendingExecution, keyed by the latest customer message (an echo
# of another of the account's numbers in a WhatsApp group replica is not one).
module ReplyChaseEpisode
  extend ActiveSupport::Concern

  REPLY_CHASE = 'reply_chase:'.freeze

  private

  # A reply chase armed before echoes stopped counting as the customer kept the echo's id in its key.
  # Read as the customer key it would get now (the latest customer message at or before that id), it is
  # the same episode while no customer wrote since. A key armed now already names a customer message.
  def customer_episode_key(key)
    id = key.delete_prefix(REPLY_CHASE).to_i
    "#{REPLY_CHASE}#{self.class.customer_messages(conversation).where(id: ..id).maximum(:id) || 0}"
  end

  # Rows armed under different echo keys, or under an echo key and the customer key, can now name the
  # same episode, which runs once: not after one of them ran, and otherwise only from the row armed on
  # the latest agent message, as re-arming one row would have done.
  def yields_reply_chase_to_peer?(current)
    peers = self.class.where(automation_rule_id: automation_rule_id, conversation_id: conversation_id)
                .where.not(id: id).where('episode_key LIKE ?', "#{REPLY_CHASE}%")
    peers.any? do |peer|
      next false if peer.skipped? || customer_episode_key(peer.episode_key) != current

      peer.executed? || ([peer.message_id.to_i, peer.id] <=> [message_id.to_i, id]).positive?
    end
  end
end
