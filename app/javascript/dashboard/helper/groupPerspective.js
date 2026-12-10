import { reactive } from 'vue';
import { CAPABILITIES, hasCapability } from 'dashboard/helper/whatsappSession';

// The number a WhatsApp group conversation is sent and acted through, per conversation: the one
// picked in "Send as" (GroupSendAsPicker), or the agent's only number in the group. It picks the
// number of the next reply and reaction and the channel features the composer reads. It never
// moves a message: every message any of the account's numbers sent sits on the right, named by
// its number (components-next/message/Message.vue).
const perspectives = reactive({});

export const setGroupPerspective = (conversationId, inboxId) => {
  perspectives[conversationId] = inboxId;
};

export const groupPerspective = conversationId =>
  perspectives[conversationId] ?? null;

// The inbox a conversation's channel features are read from. A WhatsApp group's conversation is
// kept in a hidden inbox with no number, so it is the number the agent sends and reads it through
// (the perspective above), and null while the agent has none in the group. Any other
// conversation is its own inbox's, and so is a group's replica (`group_replica`), which is a
// conversation of a real inbox answered through that inbox's number.
export const chatInboxId = chat => {
  if (!chat) return null;
  if (chat.group_type !== 'group' || chat.group_replica) {
    return chat.inbox_id ?? null;
  }
  return groupPerspective(chat.id) ?? null;
};

// The inbox the group panel acts as: the number the agent sends through, else, when the agent has
// none, one of the inboxes the group is seen through whose provider manages groups (a provider can
// change a group's subject or leave it without sending in it). Null when there is neither.
export const panelInboxId = (chat, inboxById) => {
  const sending = chatInboxId(chat);
  if (sending !== null || chat?.group_type !== 'group') return sending;

  const ids = chat.audience_inbox_ids || [];
  return (
    ids.find(id =>
      hasCapability(inboxById(id), CAPABILITIES.GROUP_MANAGEMENT)
    ) ?? null
  );
};
