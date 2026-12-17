<script setup>
import { computed, reactive, ref, watch } from 'vue';
import { groupNumberOrder } from './helpers/groupNumberOrder';
import Message from './Message.vue';
import CampaignMessage from './CampaignMessage.vue';
import UnverifiedLinkPrompt from 'dashboard/components-next/Conversation/UnverifiedLinkPrompt.vue';
import { MESSAGE_TYPES } from './constants.js';
import { useCamelCase } from 'dashboard/composables/useTransformKeys';
import { useMapGetter, useStore } from 'dashboard/composables/store.js';
import { sendAsReplicaId } from 'dashboard/helper/groupConsolidation';
import { isConsolidatedChat } from 'dashboard/store/modules/conversations/groupConsolidation';
import MessageApi from 'dashboard/api/inbox/message.js';

/**
 * Props definition for the component
 * @typedef {Object} Props
 * @property {Array} readMessages - Array of read messages
 * @property {Array} unReadMessages - Array of unread messages
 * @property {Number} currentUserId - ID of the current user
 * @property {Boolean} isAnEmailChannel - Whether this is an email channel
 * @property {Object} inboxSupportsReplyTo - Inbox reply support configuration
 * @property {Boolean} inboxSupportsEdit - Whether the inbox supports message editing
 * @property {Array} messages - Array of all messages [These are not in camelcase]
 */
const props = defineProps({
  currentUserId: {
    type: Number,
    required: true,
  },
  firstUnreadId: {
    type: [Number, String],
    default: null,
  },
  isAnEmailChannel: {
    type: Boolean,
    default: false,
  },
  inboxSupportsReplyTo: {
    type: Object,
    default: () => ({ incoming: false, outgoing: false }),
  },
  inboxSupportsEdit: {
    type: Boolean,
    default: false,
  },
  inboxSupportsReactions: {
    type: Boolean,
    default: false,
  },
  messages: {
    type: Array,
    default: () => [],
  },
  campaignHistory: {
    type: Array,
    default: () => [],
  },
});

const emit = defineEmits(['retry', 'toggleReaction']);

const allMessages = computed(() => {
  return useCamelCase(props.messages, {
    deep: true,
    stopPaths: [
      'content_attributes.translations',
      'content_attributes.whatsapp_flow_response.response_json',
    ],
  });
});

const store = useStore();
const currentChat = useMapGetter('getSelectedChat');

// In a WhatsApp group's consolidated view every replica's number reacts as itself: the agent's own
// reaction, the one a click toggles, is the one of the replica reactions go through
// (sendAsReplicaId). Null outside such a view.
const reactingReplicaId = computed(() => {
  const chat = currentChat.value;
  if (!isConsolidatedChat(store.state.conversations, chat)) return null;
  const replicas = chat.consolidatedReplicas || [];
  return replicas.length > 1 ? sendAsReplicaId(chat, replicas) : null;
});

const reactionsByMessageId = computed(() => {
  // Keep only the latest reaction per (originalMessage, sender) and drop
  // entries flagged as deleted or with empty content.
  // Normalize sender_type casing: REST jbuilder doesn't expose `sender_type`
  // (only nested `sender.type` in lowercase), while ActionCable's push_event_data
  // includes Rails class names ('User', 'Contact'). We unify on lowercase so
  // dedup keys and "isMine" comparisons stay consistent across both transports.
  const senderTypeOf = msg =>
    (msg.senderType ?? msg.sender?.type ?? '').toLowerCase();

  // Multi-device echoes (the agent reacts from the WhatsApp mobile app on the
  // same number connected to the inbox) arrive as outgoing reactions without an
  // agent. Treat them as "ours" so they show up in the chip and the preview
  // instead of falling through as ghosts.
  const isOwnInboxReaction = msg => {
    const sid = msg.senderId ?? msg.sender?.id;
    return msg.messageType === 1 && sid == null;
  };

  // Collapse "agent reacted via Chatwoot" and "agent reacted via the connected
  // phone" into the same logical actor so the chip never double-counts the
  // current user. The controller and MessagesView already treat both shapes
  // as the same toggle target.
  const isSelfReaction = msg => {
    if (isOwnInboxReaction(msg)) return true;
    const senderId = msg.senderId ?? msg.sender?.id;
    return senderTypeOf(msg) === 'user' && senderId === props.currentUserId;
  };

  // Build a sourceId → id lookup so reactions that only carry
  // `inReplyToExternalId` (WhatsApp echo/phone-originated) can still resolve
  // to a visible target when `inReplyTo` wasn't populated at save time.
  // A source id several rows share (the cards of one multi-contact share) names none of them.
  const messageIdBySourceId = new Map();
  const sharedSourceIds = new Set();
  allMessages.value
    .filter(m => !!m.sourceId && !m.contentAttributes?.isReaction)
    .forEach(m => {
      if (messageIdBySourceId.has(m.sourceId)) sharedSourceIds.add(m.sourceId);
      messageIdBySourceId.set(m.sourceId, m.id);
    });
  sharedSourceIds.forEach(sourceId => messageIdBySourceId.delete(sourceId));
  // A reaction another replica's number made points at that replica's own row, which the
  // consolidated timeline shows as another row of the same WhatsApp message: it is found by its id.
  const shownIds = new Set(allMessages.value.map(m => m.id));
  const targetOf = msg => {
    const inReplyTo = msg.contentAttributes?.inReplyTo;
    if (inReplyTo != null && shownIds.has(inReplyTo)) return inReplyTo;
    return (
      messageIdBySourceId.get(msg.contentAttributes?.inReplyToExternalId) ??
      inReplyTo
    );
  };
  const replicaOfMine = reactingReplicaId.value;
  const messagesById = new Map(allMessages.value.map(m => [m.id, m]));
  // The replica whose reaction is the agent's own on `targetId`: a private note's own replica, since
  // a note's reaction stays there, else the one reactions go through.
  const ownReplicaFor = targetId => {
    const target = messagesById.get(targetId);
    return target?.private ? target.conversationId : replicaOfMine;
  };
  const isMine = (msg, targetId) => {
    if (!isSelfReaction(msg)) return false;
    if (replicaOfMine == null) return true;
    return msg.conversationId === ownReplicaFor(targetId);
  };
  // A number's reaction is stored in its own replica and, as an echo stamped with its inbox, in
  // every other replica that heard it: in the consolidated view the echo of a number whose own
  // replica is shown would count the same reaction twice.
  const viewInboxIds = new Set(
    replicaOfMine == null
      ? []
      : (currentChat.value?.consolidatedReplicas || []).map(r => r.inbox_id)
  );
  const isShownEcho = msg =>
    viewInboxIds.has(msg.contentAttributes?.accountAuthorInboxId);

  const latestPerKey = new Map();
  allMessages.value.forEach(msg => {
    if (!msg.contentAttributes?.isReaction) return;
    if (isShownEcho(msg)) return;
    const originalId = targetOf(msg);
    if (!originalId) return;
    const senderId = msg.senderId ?? msg.sender?.id;
    const senderType = senderTypeOf(msg);
    const selfReaction = isSelfReaction(msg);
    if (!selfReaction && (senderId == null || !senderType)) return;
    // Each multi-device toggle creates a fresh Message (the backend can't
    // collapse them in place because there is no agent to scope by), so
    // dedupe them under a single key per target message, and per replica
    // in a consolidated group, where each number has its own reaction.
    const selfScope = replicaOfMine == null ? 'self' : msg.conversationId;
    const key = selfReaction
      ? `${originalId}|self|${selfScope}`
      : `${originalId}|${senderType}|${senderId}`;
    const prev = latestPerKey.get(key);
    // Use <= so a later iteration wins on timestamp ties. Cable payloads carry
    // second-resolution createdAt, so two toggles in the same second need a
    // deterministic later-wins rule to avoid pinning the chip to a stale row.
    if (!prev || (prev.createdAt ?? 0) <= (msg.createdAt ?? 0)) {
      latestPerKey.set(key, msg);
    }
  });

  const map = new Map();
  latestPerKey.forEach(reaction => {
    if (reaction.contentAttributes?.deleted) return;
    if (!reaction.content) return;
    // Mirror the first pass: an echoed reaction may carry only
    // inReplyToExternalId, so resolve via the sourceId lookup before giving up.
    const originalId = targetOf(reaction);
    if (!originalId) return;
    if (!map.has(originalId)) map.set(originalId, []);
    map.get(originalId).push({
      id: reaction.id,
      emoji: reaction.content,
      senderId: reaction.senderId ?? reaction.sender?.id,
      senderType: senderTypeOf(reaction),
      sender: reaction.sender,
      messageType: reaction.messageType,
      isMine: isMine(reaction, originalId),
    });
  });
  return map;
});

const visibleMessages = computed(() => {
  return allMessages.value.filter(msg => !msg.contentAttributes?.isReaction);
});

// firstUnreadId can point to a reaction (filtered out of visibleMessages),
// in which case the unread separator would never render. Anchor it to the
// first visible message at or after that id so the divider always shows up
// next to a real bubble.
const effectiveFirstUnreadId = computed(() => {
  if (!props.firstUnreadId) return null;
  const direct = visibleMessages.value.find(
    msg => msg.id === props.firstUnreadId
  );
  if (direct) return direct.id;
  const fallback = visibleMessages.value.find(
    msg => msg.id >= props.firstUnreadId
  );
  return fallback?.id ?? null;
});

const isGroupConversation = computed(
  () => currentChat.value?.group_type === 'group'
);
// A WhatsApp group's consolidated timeline (#1131), with rows of several replicas.
const isConsolidatedGroup = computed(
  () =>
    (currentChat.value?.consolidatedReplicaIds?.length || 0) > 1 &&
    currentChat.value?.messagesConsolidated === true
);

// The account's numbers a WhatsApp group thread names, in the order their colors follow, kept per
// conversation so loading older pages only appends (helpers/groupNumberOrder).
const keptGroupNumberOrder = reactive(new Map());
const groupNumberIds = computed(() => {
  if (!isGroupConversation.value) return [];
  return groupNumberOrder({
    kept: keptGroupNumberOrder.get(currentChat.value?.id),
    messages: visibleMessages.value,
    hiddenInboxId: currentChat.value?.inbox_id,
  });
});
watch(groupNumberIds, order => {
  const chatId = currentChat.value?.id;
  const kept = keptGroupNumberOrder.get(chatId) || [];
  if (chatId && order.length > kept.length) {
    keptGroupNumberOrder.set(chatId, order);
  }
});

// Reactions stay out of the timeline: they render as chips on the message they
// point at, not as bubbles of their own.
const unverifiedLinkPrompt = ref(null);

const timeline = computed(() => {
  const messages = visibleMessages.value.map(message => ({
    key: `message-${message.id}`,
    createdAt: message.createdAt,
    message,
  }));
  if (!props.campaignHistory.length) return messages;

  return [
    ...messages,
    ...props.campaignHistory.map(recipient => ({
      key: `campaign-${recipient.id}`,
      createdAt: recipient.sent_at,
      recipient,
    })),
  ].sort((a, b) => a.createdAt - b.createdAt);
});

// Cache for fetched reply messages to avoid duplicate API calls
const fetchedReplyMessages = reactive(new Map());

/**
 * Fetches a specific message from the API by trying to get messages around it
 * @param {number} messageId - The ID of the message to fetch
 * @param {number} conversationId - The ID of the conversation
 * @returns {Promise<Object|null>} - The fetched message or null if not found/error
 */
const fetchReplyMessage = async (messageId, conversationId) => {
  // Return cached result if already fetched
  if (fetchedReplyMessages.has(messageId)) {
    return fetchedReplyMessages.get(messageId);
  }

  try {
    const response = await MessageApi.getPreviousMessages({
      conversationId,
      before: messageId + 100,
      after: messageId - 100,
    });

    const messages = response.data?.payload || [];
    const targetMessage = messages.find(msg => msg.id === messageId);

    if (targetMessage) {
      const camelCaseMessage = useCamelCase(targetMessage);
      fetchedReplyMessages.set(messageId, camelCaseMessage);
      return camelCaseMessage;
    }

    // Cache null result to avoid repeated API calls
    fetchedReplyMessages.set(messageId, null);
    return null;
  } catch (error) {
    fetchedReplyMessages.set(messageId, null);
    return null;
  }
};

/**
 * Determines if a message should be grouped with the next message
 * @param {Object} current - Current message
 * @param {Object} next - Next message, absent at a campaign entry or the end
 * @returns {Boolean} - Whether the message should be grouped with next
 */
const shouldGroupWithNext = (current, next) => {
  if (!next || next.status === 'failed') return false;

  const nextSenderId = next.senderId ?? next.sender?.id;
  const currentSenderId = current.senderId ?? current.sender?.id;
  const hasSameSender = nextSenderId === currentSenderId;

  const nextMessageType = next.messageType;
  const currentMessageType = current.messageType;

  const areBothTemplates =
    nextMessageType === MESSAGE_TYPES.TEMPLATE &&
    currentMessageType === MESSAGE_TYPES.TEMPLATE;

  if (!hasSameSender || areBothTemplates) return false;

  if (currentMessageType !== nextMessageType) return false;

  // In a WhatsApp group, what two of the account's numbers sent is never one block: each bubble
  // is named by its own number.
  const sentVia = message =>
    message.sentViaInboxId ?? message.sent_via_inbox_id;
  if ((sentVia(current) ?? null) !== (sentVia(next) ?? null)) return false;

  // Check if messages are in the same minute by rounding down to nearest minute
  return Math.floor(next.createdAt / 60) === Math.floor(current.createdAt / 60);
};

/**
 * Gets the message that was replied to
 * @param {Object} parentMessage - The message containing the reply reference
 * @returns {Object|null} - The message being replied to, or null if not found
 */
const getInReplyToMessage = parentMessage => {
  if (!parentMessage) return null;

  const inReplyToMessageId =
    parentMessage.contentAttributes?.inReplyTo ??
    parentMessage.content_attributes?.in_reply_to;

  if (!inReplyToMessageId) return null;

  // Try to find in current messages first
  let replyMessage = props.messages?.find(msg => msg.id === inReplyToMessageId);

  // Then try store messages
  if (!replyMessage && currentChat.value?.messages) {
    replyMessage = currentChat.value.messages.find(
      msg => msg.id === inReplyToMessageId
    );
  }

  // A reply written through another replica of a consolidated group quotes that replica's own row,
  // shown here as another replica's row of the same WhatsApp message.
  const externalId =
    parentMessage.contentAttributes?.inReplyToExternalId ??
    parentMessage.content_attributes?.in_reply_to_external_id;
  if (!replyMessage && externalId) {
    const matches = (props.messages || []).filter(
      msg =>
        msg.source_id === externalId && !msg.content_attributes?.is_reaction
    );
    // Several rows share it for the cards of a multi-contact share: none is the one quoted.
    if (matches.length === 1) [replyMessage] = matches;
  }

  // Then check fetch cache
  if (!replyMessage && fetchedReplyMessages.has(inReplyToMessageId)) {
    replyMessage = fetchedReplyMessages.get(inReplyToMessageId);
  }

  // If still not found and we have conversation context, fetch it
  if (!replyMessage && currentChat.value?.id) {
    // The id is local to the replying row's replica, which in a consolidated group need not be the
    // opened chat.
    fetchReplyMessage(
      inReplyToMessageId,
      parentMessage.conversationId ??
        parentMessage.conversation_id ??
        currentChat.value.id
    );
    return null; // Let UI handle loading state
  }

  return replyMessage ? useCamelCase(replyMessage) : null;
};

// Only links in messages the visitor sent need a check before they open.
// A reply shows a quote of the message it answers, so a link in the quote belongs to that message.
const onMessageClick = event => {
  const messageId = Number(
    event.target.closest?.('[data-message-id]')?.dataset.messageId
  );
  const message = allMessages.value.find(({ id }) => id === messageId);
  const isInQuote = Boolean(event.target.closest?.('[data-reply-quote]'));
  const linkMessage = isInQuote ? getInReplyToMessage(message) : message;
  if (linkMessage?.messageType !== MESSAGE_TYPES.INCOMING) return;

  unverifiedLinkPrompt.value.interceptClick(event);
};
</script>

<template>
  <ul
    class="px-4 bg-n-surface-1"
    @click="onMessageClick"
    @auxclick="onMessageClick"
  >
    <slot name="beforeAll" />
    <template v-for="(entry, index) in timeline" :key="entry.key">
      <slot
        v-if="
          effectiveFirstUnreadId && entry.message?.id === effectiveFirstUnreadId
        "
        name="unreadBadge"
      />
      <CampaignMessage v-if="entry.recipient" :recipient="entry.recipient" />
      <Message
        v-else
        v-bind="entry.message"
        :is-email-inbox="isAnEmailChannel"
        :in-reply-to="getInReplyToMessage(entry.message)"
        :group-with-next="
          shouldGroupWithNext(entry.message, timeline[index + 1]?.message)
        "
        :group-with-previous="
          !!timeline[index - 1]?.message &&
          shouldGroupWithNext(timeline[index - 1].message, entry.message)
        "
        :is-group-conversation="isGroupConversation"
        :group-number-ids="groupNumberIds"
        :consolidated-group="isConsolidatedGroup"
        :inbox-supports-reply-to="inboxSupportsReplyTo"
        :inbox-supports-edit="inboxSupportsEdit"
        :inbox-supports-reactions="inboxSupportsReactions"
        :reactions="reactionsByMessageId.get(entry.message.id) || []"
        :current-user-id="currentUserId"
        data-clarity-mask="True"
        @retry="emit('retry', entry.message)"
        @toggle-reaction="emit('toggleReaction', $event)"
      />
    </template>
    <slot name="after" />
    <UnverifiedLinkPrompt ref="unverifiedLinkPrompt" />
  </ul>
</template>
