// The consolidated view of a WhatsApp group's replicas (Whatsapp::Groups::Consolidation on the
// server, #1131): a person who sees two or more of a group's replicas sees the group once in a list
// not filtered by inbox, and opens one timeline for it.
//
// The server keeps one replica per group in such a list, the one with the latest activity, and gives
// it the state of the other replicas that match the list's filters (`group_entry`). The store may
// hold more of them, loaded by another list or by a cable event, which are fresher than that
// snapshot and take its place.

import { reactive } from 'vue';
import wootConstants from 'dashboard/constants/globals';
import { isAIAssigneeType } from 'dashboard/helper/agentHelper';

const STATUS_RANK = { open: 0, pending: 1, snoozed: 2, resolved: 3 };

// The replica picked under "Send as" in each consolidated view, by the opened chat's id. The composer
// (ReplyBox) writes it, and a reaction from the timeline reads it.
const replicaTargets = reactive({});

export const setGroupReplicaTarget = (chatId, replicaId) => {
  if (replicaId == null) delete replicaTargets[chatId];
  else replicaTargets[chatId] = replicaId;
};

export const groupReplicaTarget = chatId => replicaTargets[chatId] ?? null;

// The replica a reaction leaves through in a consolidated view whose replicas are `replicas`: the one
// picked under "Send as" while it is one of them, the opened chat otherwise. A pick left over from
// another view, or from this chat opened in an inbox's own list, never applies.
export const sendAsReplicaId = (chat, replicas = []) => {
  if (!chat) return null;
  const target = groupReplicaTarget(chat.id);
  if (target == null || replicas.length < 2) return chat.id;
  return replicas.some(replica => replica.id === target) ? target : chat.id;
};

// The replica picked under "Send as" in a consolidated view whose replicas are `replicas`, with the
// state the replicas panel loaded for it (`reply_open`, `group_reply_reason`, `inbox_id`). Null when
// nothing else than the opened chat is picked: what the view shows about replying is then the opened
// chat's own.
export const sendAsReplica = (chat, replicas = []) => {
  const id = sendAsReplicaId(chat, replicas);
  if (id == null || id === chat.id) return null;
  return replicas.find(replica => replica.id === id) || null;
};

// Whether the conversation a reply goes to is held, while pending, by an agent bot or an assistant,
// which keeps the editor on private notes and offers to take it over (#1158): `replica`, the one
// picked under "Send as" with the state the replicas panel loaded for it, when there is one, the
// opened `chat` otherwise.
export const isAIOwnedPending = (replica, chat) => {
  const status = replica ? replica.status : chat?.status;
  const assigneeType = replica
    ? replica.assignee_type
    : chat?.meta?.assignee_type;
  return (
    status === wootConstants.STATUS_TYPE.PENDING &&
    isAIAssigneeType(assigneeType)
  );
};

// The conversation a reaction to `message` is posted to. A private note's reaction stays on the
// note's own replica. Any other reaction goes out through sendAsReplicaId, and the server points it
// at that replica's own row of the same group message (Whatsapp::Groups::Consolidation.own_row).
export const reactionConversationId = (chat, message, replicas = []) => {
  if (!chat) return null;
  if (message?.private) return message.conversation_id ?? chat.id;
  return sendAsReplicaId(chat, replicas);
};

export const isGroupReplica = conversation =>
  conversation?.group_replica === true;

const groupKey = conversation => conversation.meta?.sender?.id;

const ownSnapshot = conversation =>
  (conversation.group_entry || []).find(
    replica => replica.id === conversation.id
  );

// The group messages a replica has not seen yet, by the key of the group message each row carries.
// A count above the keys known (a cable event that carried only the count) is made up with keys of
// the replica's own, so it is never undercounted, and keys above the count (read since) are dropped.
const unreadKeys = (id, keys, count) => {
  const known = (keys || []).slice(0, count ?? undefined);
  for (let index = known.length; index < (count || 0); index += 1) {
    known.push(`c${id}-${index}`);
  }
  return known;
};

const loadedState = conversation => {
  const snapshot = ownSnapshot(conversation);
  return {
    id: conversation.id,
    status: conversation.status,
    lastActivityAt: conversation.last_activity_at ?? conversation.timestamp,
    unreadKeys: unreadKeys(
      conversation.id,
      conversation.group_unread_keys ?? snapshot?.unread_keys,
      conversation.unread_count
    ),
  };
};

const snapshotState = replica => ({
  id: replica.id,
  status: replica.status,
  lastActivityAt: replica.last_activity_at,
  unreadKeys: replica.unread_keys || [],
});

const mostActive = states =>
  states.reduce(
    (best, state) =>
      (STATUS_RANK[state.status] ?? 99) < (STATUS_RANK[best] ?? 99)
        ? state.status
        : best,
    states[0].status
  );

// One entry for the replicas of a group: the first of them in the list's order, with the status of
// the most active one, the group messages not seen in any of them (each once) and the latest
// activity.
const buildEntry = (members, storedIds) => {
  const [lead] = members;
  const loadedIds = new Set(members.map(member => member.id));
  const states = members.map(loadedState);
  members.forEach(member => {
    (member.group_entry || []).forEach(replica => {
      // A replica the store holds is fresher than the snapshot, and one it holds that is not in
      // this list no longer matches its filters.
      if (loadedIds.has(replica.id) || storedIds.has(replica.id)) return;
      loadedIds.add(replica.id);
      states.push(snapshotState(replica));
    });
  });
  if (states.length < 2) return lead;

  const unread = new Set(states.flatMap(state => state.unreadKeys));
  const lastActivityAt = Math.max(
    ...states.map(state => state.lastActivityAt || 0)
  );
  return {
    ...lead,
    status: mostActive(states),
    unread_count: unread.size,
    timestamp: Math.max(lead.timestamp || 0, lastActivityAt),
    group_consolidated_ids: states.map(state => state.id),
  };
};

// The list with each group's replicas as one entry, where the first of them stood. `storedIds` are
// the ids of every conversation the store holds.
export const consolidateGroupReplicas = (list, storedIds = new Set()) => {
  const groups = new Map();
  const result = [];
  list.forEach(conversation => {
    const key = isGroupReplica(conversation) ? groupKey(conversation) : null;
    if (key == null) {
      result.push(conversation);
      return;
    }
    if (groups.has(key)) {
      groups.get(key).members.push(conversation);
      return;
    }
    groups.set(key, { index: result.length, members: [conversation] });
    result.push(conversation);
  });
  groups.forEach(({ index, members }) => {
    result[index] = buildEntry(members, storedIds);
  });
  return result;
};

// Whether a group message's row is better to show than another row of the same message: the row the
// account wrote (not an echo another number received), then the one of the conversation opened.
const echo = message =>
  message.content_attributes?.account_author_inbox_id != null;

const rank = (message, chatId) =>
  (echo(message) ? 2 : 0) + (message.conversation_id === chatId ? 0 : 1);

export const betterGroupRow = (candidate, current, chatId) => {
  const candidateRank = rank(candidate, chatId);
  const currentRank = rank(current, chatId);
  if (candidateRank !== currentRank) return candidateRank < currentRank;
  return candidate.id < current.id;
};

// Each group message once in a consolidated timeline, keeping the better row.
export const dedupeGroupMessages = (messages, chatId) => {
  const kept = new Map();
  messages.forEach(message => {
    const key = message.group_content_key;
    if (!key) return;
    const current = kept.get(key);
    if (!current || betterGroupRow(message, current, chatId)) {
      kept.set(key, message);
    }
  });
  return messages.filter(
    message =>
      !message.group_content_key ||
      kept.get(message.group_content_key) === message
  );
};
