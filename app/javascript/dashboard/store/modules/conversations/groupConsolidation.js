// The store's side of a WhatsApp group's consolidated view (dashboard/helper/groupConsolidation and
// Whatsapp::Groups::Consolidation on the server, #1131).
import ConversationApi from 'dashboard/api/inbox/conversation';
import {
  findPendingMessageIndex,
  insertImported,
  isStaleConversation,
} from './helpers';
import {
  betterGroupRow,
  dedupeGroupMessages,
  sendAsReplicaId,
} from 'dashboard/helper/groupConsolidation';
import { isAIAssigneeType } from 'dashboard/helper/agentHelper';

// A group replica opened outside an inbox's own list is shown consolidated. The server answers with
// the replica's plain timeline when the person sees no other replica of the group.
export const isConsolidatedChat = (state, chat) =>
  chat?.group_replica === true && !state.currentInbox;

// The conversation an action on `chat` runs on: in a consolidated view, the replica picked under
// "Send as" (sendAsReplicaId), elsewhere `chat` itself.
export const actionConversationId = (state, chat) => {
  if (!chat) return null;
  if (!isConsolidatedChat(state, chat)) return chat.id;
  return sendAsReplicaId(chat, chat.consolidatedReplicas || []);
};

// A sibling's row goes in by time, the way ADD_MESSAGE files imported history: one older than the
// first loaded message waits for the paging back unless the thread is loaded to its start, because
// that first message is the cursor of the next page.
const placeByTime = insertImported;

// The list's preview merges the row the server sent with the chat and the one the timeline holds under
// the same id. A consolidated timeline drops that row when another replica's shows the message, so what
// it held goes to the preview first: the server may have sent it before its content arrived (#1216).
// Unless it is older than what the preview shows: updates can arrive out of order.
const keepInPreview = (chat, row) => {
  const listed = chat.last_non_activity_message;
  if (!row || listed?.id !== row.id) return;
  if (Date.parse(row.updated_at) < Date.parse(listed.updated_at)) return;
  chat.last_non_activity_message = { ...listed, ...row };
};

const keepListedInPreview = chat => {
  const listedId = chat.last_non_activity_message?.id;
  keepInPreview(
    chat,
    chat.messages.find(({ id }) => id === listedId)
  );
};

const dedupeTimeline = (chat, messages) => {
  keepListedInPreview(chat);
  chat.messages = dedupeGroupMessages(messages, chat.id);
};

// A row of another replica, for the consolidated timeline open on `chat`.
const mergeSiblingRow = (chat, message) => {
  const pendingIndex = findPendingMessageIndex(chat, message);
  const key = message.group_content_key;
  if (pendingIndex !== -1) {
    chat.messages[pendingIndex] = message;
    // A reply gets its key only when the provider confirms it, after the echo of it may already be
    // here under the same key (#1186).
    if (key) dedupeTimeline(chat, chat.messages);
    return;
  }
  const sameIndex = key
    ? chat.messages.findIndex(existing => existing.group_content_key === key)
    : -1;
  if (sameIndex === -1) {
    placeByTime(chat, message);
  } else if (betterGroupRow(message, chat.messages[sameIndex], chat.id)) {
    keepInPreview(chat, chat.messages[sameIndex]);
    chat.messages[sameIndex] = message;
  }
};

// The copy of the row the timeline already held goes: one stored with nothing to show has no key until
// its content arrives (#1216).
const dropOwnRow = (chat, message) => {
  chat.messages = chat.messages.filter(({ id }) => id !== message.id);
  keepInPreview(chat, message);
};

// Whether the open chat's own row for a group message is to be dropped because the timeline already
// shows a better row of it, from another replica. A worse one it replaces.
const ownRowSuperseded = (chat, message) => {
  const key = message.group_content_key;
  if (!key) return false;
  const otherIndex = chat.messages.findIndex(
    existing => existing.group_content_key === key && existing.id !== message.id
  );
  if (otherIndex === -1) return false;
  if (betterGroupRow(chat.messages[otherIndex], message, chat.id)) {
    dropOwnRow(chat, message);
    return true;
  }
  chat.messages.splice(otherIndex, 1);
  return false;
};

// Runs before ADD_MESSAGE's own work. Keeps the unread rows of the replica and of the consolidated
// entries that carry it up to date, and puts a sibling replica's row in the consolidated timeline
// that is open. True when ADD_MESSAGE has nothing left to do.
// A replica of the consolidated view open on `open`: one of its replicas, or, when the replicas
// panel did not load, one whose rows the timeline already shows (a note answered in its own replica
// lands there, failed or sent, and stays where the agent can retry it).
const inOpenView = (state, open, conversationId) =>
  open.consolidatedReplicaIds?.includes(conversationId) ||
  (isConsolidatedChat(state, open) &&
    (open.messages || []).some(
      message => message.conversation_id === conversationId
    ));

export const routeGroupMessage = (state, message) => {
  const { conversation_id: conversationId, conversation } = message;
  const keys = conversation?.group_unread_keys;
  state.allConversations.forEach(chat => {
    if (chat.id === conversationId) {
      if (keys) chat.group_unread_keys = keys;
      return;
    }
    const replica = chat.group_entry?.find(
      entry => entry.id === conversationId
    );
    if (!replica) return;
    if (keys) replica.unread_keys = keys;
    if (conversation?.last_activity_at) {
      replica.last_activity_at = conversation.last_activity_at;
    }
  });

  // A consolidated timeline held for a chat not on screen misses this row: it is loaded again when
  // the chat is opened (setActiveChat), before its replicas are marked seen.
  state.allConversations.forEach(chat => {
    if (
      chat.id !== state.selectedChatId &&
      chat.id !== conversationId &&
      chat.messagesConsolidated &&
      chat.consolidatedReplicaIds?.includes(conversationId)
    ) {
      chat.groupTimelineStale = true;
    }
  });

  const open = state.allConversations.find(
    chat => chat.id === state.selectedChatId
  );
  if (!open || !inOpenView(state, open, conversationId)) return false;
  if (conversationId === open.id) return ownRowSuperseded(open, message);

  mergeSiblingRow(open, message);
  return false;
};

// A replica's state as the replicas panel loaded it, brought up to date by an event about that
// replica's conversation: who holds it and its status decide the bot lock and the take-over banner
// while it is picked under "Send as" (#1158), and the panel is otherwise read only when it opens. An
// event older than what the snapshot already holds (the panel's load or a later event) is out of order
// and changes nothing.
export const refreshReplicaSnapshots = (state, conversation) => {
  if (!conversation?.id) return;
  state.allConversations.forEach(chat => {
    const replica = (chat.consolidatedReplicas || []).find(
      row => row.id === conversation.id
    );
    if (!replica || isStaleConversation(conversation, replica)) return;
    if (conversation.updated_at !== undefined) {
      replica.updated_at = conversation.updated_at;
    }
    if (conversation.status !== undefined) replica.status = conversation.status;
    const meta = conversation.meta;
    if (!meta || !('assignee_type' in meta)) return;
    replica.assignee_type = meta.assignee_type ?? null;
    replica.assignee =
      meta.assignee_type === 'User' && meta.assignee
        ? { id: meta.assignee.id, name: meta.assignee.name }
        : null;
    replica.ai_assignee =
      isAIAssigneeType(meta.assignee_type) && meta.assignee
        ? { id: meta.assignee.id, name: meta.assignee.name }
        : null;
  });
};

// A consolidated timeline's rows by time, after `page` was merged into it. The merge puts a page in
// front of the rows held, which is its place only when the page holds nothing newer than them, and
// another replica's rows can be (#1196). Rows of the same second keep the server's order.
const orderTimeline = (chat, page, openedAt) => {
  const pageStart = Math.min(...page.map(message => message.created_at));
  const position = new Map(page.map((message, index) => [message.id, index]));
  const positionOf = message => position.get(message.id) ?? page.length;
  // Before the first page the chat holds the opened replica's last message, from the conversation
  // list, and what arrived meanwhile. A row older than that page is left to the paging back: as the
  // first row it would be the cursor of the next page, which would skip the rows in between. The
  // message the chat was opened at stays: the page after it starts past it.
  const awaitsPaging = message =>
    chat.dataFetched === undefined &&
    message.id !== Number(openedAt) &&
    page.length > 0 &&
    message.created_at < pageStart;
  return chat.messages
    .filter(message => !awaitsPaging(message))
    .sort(
      (a, b) => a.created_at - b.created_at || positionOf(a) - positionOf(b)
    );
};

const sameIds = (a, b) =>
  a.length === b.length && a.every(id => b.includes(id));

export const groupMutations = {
  // The replicas of the consolidated view open on `id`, each with its state.
  SET_GROUP_CONSOLIDATION(state, { id, replicas }) {
    const chat = state.allConversations.find(c => c.id === id);
    if (!chat) return;
    chat.consolidatedReplicas = replicas;
    chat.consolidatedReplicaIds = replicas.map(replica => replica.id);
  },
  // Opening the consolidated view marks every visible replica as seen.
  SET_GROUP_REPLICAS_SEEN(state, { ids }) {
    state.allConversations.forEach(chat => {
      if (ids.includes(chat.id)) {
        chat.unread_count = 0;
        chat.group_unread_keys = [];
      }
      (chat.group_entry || []).forEach(replica => {
        if (ids.includes(replica.id)) replica.unread_keys = [];
      });
    });
  },
  // The messages a chat holds were loaded for the other view (plain or consolidated): they go, and
  // the chat loads again for the one asked.
  RESET_GROUP_TIMELINE(state, id) {
    const chat = state.allConversations.find(c => c.id === id);
    if (!chat) return;
    keepListedInPreview(chat);
    chat.messages = [];
    chat.dataFetched = undefined;
    chat.allMessagesLoaded = false;
    chat.groupTimelineStale = false;
  },
  SET_GROUP_TIMELINE_LOADED(state, { id, consolidated, page = [], openedAt }) {
    const chat = state.allConversations.find(c => c.id === id);
    if (!chat) return;
    chat.messagesConsolidated = consolidated;
    // The page the server answered shows each group message once, but the row the list carried as the
    // chat's last message may be another row of one of them.
    if (consolidated) dedupeTimeline(chat, orderTimeline(chat, page, openedAt));
  },
};

export const groupActions = {
  async fetchGroupReplicas({ commit, dispatch, state }, id) {
    const { data } = await ConversationApi.getConsolidatedGroupReplicas(id);
    const replicas = data?.replicas || [];
    const chat = state.allConversations.find(c => c.id === id);
    const before = chat?.consolidatedReplicaIds;
    commit('SET_GROUP_CONSOLIDATION', { id, replicas });
    // The replicas this person sees changed since the timeline was loaded (an inbox's access taken
    // away or granted): what is held may show another inbox's notes, or miss a replica's rows. It is
    // thrown away and loaded again for the replicas seen now.
    if (
      before &&
      chat.dataFetched !== undefined &&
      chat.messagesConsolidated &&
      !sameIds(before, chat.consolidatedReplicaIds)
    ) {
      commit('RESET_GROUP_TIMELINE', id);
      await dispatch('fetchPreviousMessages', { conversationId: id });
      commit('SET_CHAT_DATA_FETCHED', id);
    }
    return replicas;
  },
  async markGroupReplicasSeen({ commit }, { id, replicaIds }) {
    await ConversationApi.markGroupReplicasSeen(id);
    commit('SET_GROUP_REPLICAS_SEEN', { ids: replicaIds });
  },
};
