import { reactive } from 'vue';

// The number a WhatsApp group conversation is read from, per conversation: the one picked in
// "Send as" (GroupSendAsPicker), or the agent's only number in the group. The messages that
// number sent sit on the right and those of the account's other numbers on the left, named by
// their inbox. Only the display follows it; what is stored never changes.
const perspectives = reactive({});

export const setGroupPerspective = (conversationId, inboxId) => {
  perspectives[conversationId] = inboxId;
};

export const groupPerspective = conversationId =>
  perspectives[conversationId] ?? null;

// The inbox a conversation's channel features are read from. A WhatsApp group's conversation is
// kept in a hidden inbox with no number, so it is the number the agent sends and reads it through
// (the perspective above), and null while the agent has none in the group. Any other
// conversation is its own inbox's.
export const chatInboxId = chat => {
  if (!chat) return null;
  if (chat.group_type !== 'group') return chat.inbox_id ?? null;
  return groupPerspective(chat.id) ?? null;
};
