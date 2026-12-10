import { reactive } from 'vue';
import ConversationApi from 'dashboard/api/inbox/conversation';

// Why a WhatsApp group contact's conversation left in a real inbox is closed, and
// the group's own conversation to open from it (Whatsapp::Groups::ReplyNotice on the
// server). The reason travels in the conversation payload, but the link depends on
// who asks, so both are asked for the conversation that is open, and asked again on
// each update of it: a switch in another inbox changes who may open the group's
// conversation without changing this conversation's reason.
const notices = reactive({});

export function useGroupReplyNotice() {
  const noticeFor = conversationId => notices[conversationId] || null;

  const load = async conversationId => {
    if (!conversationId) return null;
    try {
      const { data } =
        await ConversationApi.getGroupReplyNotice(conversationId);
      notices[conversationId] = data || null;
    } catch {
      notices[conversationId] = null;
    }
    return notices[conversationId];
  };

  return { noticeFor, load };
}
