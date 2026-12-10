import { reactive } from 'vue';
import ConversationApi from 'dashboard/api/inbox/conversation';

// The group's own conversation to open from a WhatsApp group contact's conversation
// left in a real inbox (Whatsapp::Groups::ReplyNotice on the server). The reason
// travels in the conversation payload; the link depends on who asks, so it is asked
// for the conversation that is open, keyed by its id and the reason it was asked for,
// and asked again when the reason changes (the group turned on or off here).
const threads = reactive({});

const keyFor = (conversationId, reason) => `${conversationId}:${reason}`;

export function useGroupReplyNotice() {
  const threadIdFor = (conversationId, reason) =>
    threads[keyFor(conversationId, reason)] || null;

  const load = async (conversationId, reason) => {
    if (!conversationId || !reason) return null;
    const key = keyFor(conversationId, reason);
    try {
      const { data } =
        await ConversationApi.getGroupReplyNotice(conversationId);
      threads[key] = data?.thread_id || null;
    } catch {
      threads[key] = null;
    }
    return threads[key];
  };

  return { threadIdFor, load };
}
