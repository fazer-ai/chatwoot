# Reply-chase episodes of AutomationRulePendingExecution, keyed by the latest customer message (an echo
# of another of the account's numbers in a WhatsApp group replica is not one).
module ReplyChaseEpisode
  extend ActiveSupport::Concern

  REPLY_CHASE = 'reply_chase:'.freeze

  private

  # A reply chase armed before echoes stopped counting as the customer kept the echo's id in its key.
  # The current key names the latest customer message, so a key at or past it (an echo after that
  # message, or the message itself) names the same episode, and one before it names an ended one.
  def same_reply_chase_episode?(key, current)
    key.delete_prefix(REPLY_CHASE).to_i >= current.delete_prefix(REPLY_CHASE).to_i
  end

  # Rows armed under different echo keys, or under an echo key and the customer key, can now name the
  # same episode, which runs once. A peer that ran, or may have started its actions, has consumed it
  # whatever its message. Otherwise only the row armed on the latest agent message runs, as re-arming one
  # row would have done. Skipped peers hold nothing back.
  def yields_reply_chase_to_peer?(current)
    reply_chase_peers.any? do |peer|
      next false unless same_reply_chase_episode?(peer.episode_key, current)

      peer.executed? || peer.executing? || ([peer.message_id.to_i, peer.id] <=> [message_id.to_i, id]).positive?
    end
  end

  def reply_chase_peers
    self.class.where(automation_rule_id: automation_rule_id, conversation_id: conversation_id)
        .where.not(id: id).where.not(status: :skipped)
        .where(self.class.arel_table[:episode_key].matches("#{REPLY_CHASE}%"))
        .select(:id, :status, :message_id, :episode_key)
  end
end
