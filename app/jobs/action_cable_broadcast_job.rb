class ActionCableBroadcastJob < ApplicationJob
  queue_as :critical
  include Events::Types

  CONVERSATION_UPDATE_EVENTS = [
    CONVERSATION_READ,
    CONVERSATION_UPDATED,
    TEAM_CHANGED,
    ASSIGNEE_CHANGED,
    CONVERSATION_STATUS_CHANGED
  ].freeze

  # widget_members are contact sessions. They get widget_data, or the widget payload of a refreshed conversation.
  def perform(members, event_name, data, widget_members: [], widget_data: nil)
    return if members.blank? && widget_members.blank?
    return broadcast_read_state(members, data) if event_name == CONVERSATION_READ_STATE_CHANGED

    conversation = latest_conversation(event_name, data)
    broadcast_to_members(members, event_name, conversation ? refreshed_data(conversation, event_name, data) : data)
    broadcast_to_members(widget_members, event_name, conversation ? refreshed_widget_data(conversation, data) : widget_data)
  end

  private

  def broadcast_read_state(members, data)
    conversation = Conversation.find_by(account_id: data[:account_id], display_id: data[:id])
    return unless conversation

    payload = data.slice(:account_id, :id).merge(
      inbox_id: conversation.inbox_id,
      agent_last_seen_at: conversation.agent_last_seen_at.to_i,
      unread_count: conversation.unread_incoming_messages.count
    )
    broadcast_to_members(members, CONVERSATION_READ_STATE_CHANGED, payload)
  end

  # Ensures that only the latest available data is sent to prevent UI issues
  # caused by out-of-order events during high-traffic periods. This prevents
  # the conversation job from processing outdated data.
  def latest_conversation(event_name, data)
    return unless CONVERSATION_UPDATE_EVENTS.include?(event_name)

    Account.find(data[:account_id]).conversations.find_by!(display_id: data[:id])
  end

  def refreshed_data(conversation, event_name, data)
    broadcast_data = conversation.push_event_data.merge(account_id: data[:account_id])
    # Refresh the values, preserve the shape. Contact-bound broadcasts arrive
    # here already narrowed to the contact allowlist (ActionCableListener
    # #broadcast_to_contact), and rebuilding from the conversation row would
    # hand the contact back the whole agent payload. Keeping to the keys the
    # caller sent means this job never has to know which those are — including
    # the ones Pro and Enterprise add.
    broadcast_data = broadcast_data.slice(*data.keys)
    # The refreshed payload comes from the conversation row; transient per-event
    # metadata set by the listener (eg. `source: 'reaction_toggle'` so the
    # frontend skips SCROLL_TO_MESSAGE) lives only on the original `data` hash,
    # so carry it forward explicitly.
    broadcast_data[:event_metadata] = data[:event_metadata] if data[:event_metadata].present?
    if event_name == ASSIGNEE_CHANGED
      # Keep the original assignment together even when the conversation is
      # refreshed. The dashboard checks its identity against the current owner.
      # Other events omit this field so unrelated updates cannot overwrite it.
      broadcast_data[:assignment] = {
        automatic: data[:automatic_assignment] == true,
        assignee_id: data.dig(:meta, :assignee, :id),
        assignee_type: data.dig(:meta, :assignee_type),
        updated_at: data[:updated_at]
      }
    end
    broadcast_data
  end

  def refreshed_widget_data(conversation, data)
    conversation.widget_push_event_data.merge(account_id: data[:account_id])
  end

  def broadcast_to_members(members, event_name, broadcast_data)
    members.each do |member|
      ActionCable.server.broadcast(
        member,
        {
          event: event_name,
          data: broadcast_data
        }
      )
    end
  end
end
