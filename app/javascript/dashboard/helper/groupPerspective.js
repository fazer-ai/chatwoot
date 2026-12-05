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
