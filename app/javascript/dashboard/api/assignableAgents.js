/* global axios */
import ApiClient from './ApiClient';

class AssignableAgents extends ApiClient {
  constructor() {
    super('assignable_agents', { accountScoped: true });
  }

  // `conversationId` asks for a WhatsApp group's conversation, which is assigned to the agents of
  // the inboxes it is seen through rather than to those of the hidden inbox that keeps it.
  get(inboxIds, { includeAIAssignees = false, conversationId = null } = {}) {
    return axios.get(this.url, {
      params: {
        inbox_ids: inboxIds,
        ...(includeAIAssignees ? { include_ai_assignees: true } : {}),
        ...(conversationId ? { conversation_id: conversationId } : {}),
      },
    });
  }
}

export default new AssignableAgents();
