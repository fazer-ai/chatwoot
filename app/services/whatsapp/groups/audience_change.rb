# What follows a WhatsApp group being turned on or off in an inbox, or its conversation moving
# (Whatsapp::Groups::Enable, Whatsapp::Groups::Disable): who sees the conversation changed
# (GroupAudience), and what is kept per inbox has to follow. Runs after the write, outside the
# silenced block, since neither the cached counts nor the search index are reached from inside it.
#
# - The sidebar's unread counts, cached per inbox, are recalculated for the group's
#   conversations, and the dashboards of whoever lost the group are told to read them again.
# - Open dashboards are told the group's new state.
# - Advanced search indexes each message with the inboxes its conversation is seen through,
#   so the group's messages are indexed again.
class Whatsapp::Groups::AudienceChange
  include Events::Types

  # `moves` are the conversations Whatsapp::Groups::Move moved, with what changed. `turned_off`
  # are the inboxes the group was just turned off in.
  def initialize(group_contact:, moves: [], turned_off: [])
    @group_contact = group_contact
    @moves = moves.to_h
    @turned_off = turned_off.compact
  end

  def perform
    conversations.each do |conversation|
      Conversations::UnreadCounts::Notifier.new(conversation, changed_attributes: @moves[conversation]).perform
    end
    tell_inboxes_turned_off
    refresh_dashboards
    reindex_for_search
  end

  private

  def conversations
    @conversations ||= (@moves.keys + @group_contact.conversations.group_type_group.to_a).uniq(&:id)
  end

  # The members of an inbox the group was turned off in no longer receive the conversation's
  # pushes (GroupAudience#audience_members), so their counts are told apart.
  def tell_inboxes_turned_off
    return if conversations.empty? || !@group_contact.account.feature_enabled?('conversation_unread_counts')

    @turned_off.each do |inbox_id|
      Rails.configuration.dispatcher.dispatch(CONVERSATION_UNREAD_COUNT_CHANGED, Time.zone.now,
                                              conversation_data: { account_id: @group_contact.account_id, inbox_id: inbox_id })
    end
  end

  # A conversation that did not move was not saved, and an open dashboard would keep the group's
  # previous state (the notice in place of the composer, the numbers to send as) until a reload.
  # Pushed to the dashboards only: no automation or webhook takes it for a change of the
  # conversation.
  def refresh_dashboards
    conversations.each do |conversation|
      next if @moves.key?(conversation)

      ActionCableListener.instance.conversation_updated(Events::Base.new(CONVERSATION_UPDATED, Time.zone.now, conversation: conversation.reload))
    end
  end

  def reindex_for_search
    return unless ChatwootApp.advanced_search_allowed?
    return if conversations.empty?

    ids = conversations.map(&:id)
    ActiveRecord.after_all_transactions_commit { ::Message.where(conversation_id: ids).reindex(mode: :async) }
  end
end
