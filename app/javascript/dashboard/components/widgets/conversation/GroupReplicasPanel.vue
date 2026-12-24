<script setup>
import { computed, onMounted, onUnmounted, ref, watch } from 'vue';
import { emitter } from 'shared/helpers/mitt';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import { useI18n } from 'vue-i18n';
import { useRoute } from 'vue-router';
import { useStore } from 'vuex';
import { useAlert } from 'dashboard/composables';
import { useMapGetter } from 'dashboard/composables/store';
import { useConversationRequiredAttributes } from 'dashboard/composables/useConversationRequiredAttributes';
import ConversationApi from 'dashboard/api/inbox/conversation';
import { conversationUrl, frontendURL } from 'dashboard/helper/URLHelper';
import ConversationResolveAttributesModal from 'dashboard/components-next/ConversationWorkflow/ConversationResolveAttributesModal.vue';
import Select from 'dashboard/components-next/select/Select.vue';
import TeleportWithDirection from 'dashboard/components-next/TeleportWithDirection.vue';

// The replicas of a WhatsApp group this person sees, in the group's consolidated view
// (Whatsapp::Groups::Consolidation on the server, #1131): each inbox's status and assignee, and the
// actions that act on that inbox's conversation alone. Opening the view marks every replica as seen.
// With a single replica visible the conversation is shown plain, and so is this.
const props = defineProps({
  chat: { type: Object, required: true },
});

const { t } = useI18n();
const route = useRoute();
const store = useStore();
const assignableAgents = useMapGetter(
  'inboxAssignableAgents/getAssignableAgents'
);

const { requiredAttributes, checkMissingAttributes } =
  useConversationRequiredAttributes();

const replicas = computed(() => props.chat.consolidatedReplicas || []);
const isConsolidated = computed(() => replicas.value.length > 1);
const isOpen = ref(false);
const toggleRef = ref(null);
const panelStyle = ref({});
const busyId = ref(null);
const resolveAttributesModalRef = ref(null);
let latestAsk = 0;

const load = async () => {
  latestAsk += 1;
  const ask = latestAsk;
  try {
    await store.dispatch('fetchGroupReplicas', props.chat.id);
  } catch {
    // The panel keeps what it had.
  }
  return ask === latestAsk;
};

// A reconnect may follow a change in which inboxes this person sees: the replicas are read again,
// and fetchGroupReplicas reloads the timeline when they changed.
const onReconnect = () => load();
onMounted(() =>
  emitter.on(BUS_EVENTS.WEBSOCKET_RECONNECT_COMPLETED, onReconnect)
);
onUnmounted(() =>
  emitter.off(BUS_EVENTS.WEBSOCKET_RECONNECT_COMPLETED, onReconnect)
);

watch(
  () => props.chat.id,
  () => {
    isOpen.value = false;
    load();
  },
  { immediate: true }
);

// Every visible replica is marked seen once the consolidated timeline has loaded for this chat, not
// when the list of replicas arrives: a timeline that failed to load leaves them unread.
const seenFor = ref(null);
watch(
  () => [
    props.chat.id,
    props.chat.dataFetched,
    props.chat.messagesConsolidated,
    replicas.value.length,
    props.chat.groupTimelineStale,
  ],
  ([id, fetched, consolidated, count, stale]) => {
    if (seenFor.value === id || !fetched || !consolidated || count < 2) return;
    if (stale) return;
    seenFor.value = id;
    store
      .dispatch('markGroupReplicasSeen', {
        id,
        replicaIds: replicas.value.map(replica => replica.id),
      })
      .catch(() => {});
  },
  { immediate: true }
);
// A replica's state changing under the view (a cable event on the open one, or the panel's own
// action) is read again.
watch(
  () => [props.chat.status, props.chat.meta?.assignee?.id],
  () => load()
);

const STATUS_LABELS = {
  open: 'CHAT_LIST.CHAT_STATUS_FILTER_ITEMS.open.TEXT',
  pending: 'CHAT_LIST.CHAT_STATUS_FILTER_ITEMS.pending.TEXT',
  snoozed: 'CHAT_LIST.CHAT_STATUS_FILTER_ITEMS.snoozed.TEXT',
  resolved: 'CHAT_LIST.CHAT_STATUS_FILTER_ITEMS.resolved.TEXT',
};
const statusLabel = status =>
  STATUS_LABELS[status] ? t(STATUS_LABELS[status]) : status;

// Why the replica cannot be answered (Whatsapp::Groups::ReplyNotice), in short.
const replyClosedLabel = replica => {
  const labels = {
    number_left: t('CONVERSATION.GROUP_REPLICAS.NUMBER_LEFT'),
    group_off: t('CONVERSATION.GROUP_REPLICAS.GROUP_OFF'),
    unsupported: t('CONVERSATION.GROUP_REPLICAS.UNSUPPORTED'),
  };
  return (
    labels[replica.group_reply_reason] ||
    t('CONVERSATION.GROUP_REPLICAS.REPLY_CLOSED')
  );
};

// The option of the bot or assistant holding a replica: shown as who answers, never one to pick.
const AI_ASSIGNEE = 'ai';
const assigneeValue = replica => {
  if (replica.assignee) return String(replica.assignee.id);
  return replica.ai_assignee ? AI_ASSIGNEE : '';
};

// Each replica is handed only to the agents its own inbox can assign (administrators included), the
// same list the conversation's own assignee picker offers.
const agentOptions = replica => {
  const agents = assignableAgents.value(replica.inbox_id) || [];
  const options = agents.map(agent => ({
    value: String(agent.id),
    label: agent.available_name || agent.name,
  }));
  const current = replica.assignee;
  if (current && !options.some(o => o.value === String(current.id))) {
    options.push({ value: String(current.id), label: current.name });
  }
  if (assigneeValue(replica) === AI_ASSIGNEE) {
    options.unshift({ value: AI_ASSIGNEE, label: replica.ai_assignee.name });
  }
  return [
    { value: '', label: t('CONVERSATION.GROUP_REPLICAS.UNASSIGNED') },
    ...options,
  ];
};

const loadAssignable = () => {
  const inboxIds = [...new Set(replicas.value.map(r => r.inbox_id))];
  inboxIds.forEach(inboxId =>
    store.dispatch('inboxAssignableAgents/fetch', [inboxId]).catch(() => {})
  );
};

// The panel is drawn on the page's top layer, under its toggle: the header around it clips.
const toggle = () => {
  if (isOpen.value) {
    isOpen.value = false;
    return;
  }
  const rect = toggleRef.value?.getBoundingClientRect();
  if (rect) {
    panelStyle.value = {
      top: `${rect.bottom + 4}px`,
      left: `${Math.max(8, Math.min(rect.left, window.innerWidth - 424))}px`,
    };
  }
  isOpen.value = true;
  load();
  loadAssignable();
};

const act = async (replica, action) => {
  busyId.value = replica.id;
  try {
    await action();
  } catch {
    useAlert(
      t('CONVERSATION.GROUP_REPLICAS.ACTION_ERROR', {
        inboxName: replica.inbox_name,
      })
    );
  } finally {
    busyId.value = null;
    load();
  }
};

const setStatus = (replica, status) =>
  ConversationApi.toggleStatus({ conversationId: replica.id, status });

// Asks for the required attributes the replica is missing, as the conversation's own resolve button
// does. They are read from the server: the list may not hold this replica, and without them the
// prompt would ask for what is already filled. A read that fails resolves nothing.
const resolve = replica =>
  act(replica, async () => {
    if (requiredAttributes.value.length) {
      const chatId = props.chat.id;
      const { data } = await ConversationApi.show(replica.id);
      const customAttributes = data.custom_attributes || {};
      const { hasMissing, missing } = checkMissingAttributes(customAttributes);
      if (hasMissing) {
        // The person moved to another conversation meanwhile: nothing to ask there.
        if (chatId === props.chat.id) {
          resolveAttributesModalRef.value?.open(missing, customAttributes, {
            replica,
          });
        }
        return;
      }
    }
    await setStatus(replica, 'resolved');
  });

// Only the fields filled in are sent, merged on the server into what the replica has by then.
const resolveWithAttributes = ({ attributes, context: { replica } }) =>
  act(replica, async () => {
    await store.dispatch('updateCustomAttributes', {
      conversationId: replica.id,
      customAttributes: attributes,
      merge: true,
    });
    await setStatus(replica, 'resolved');
  });

const toggleStatus = replica =>
  replica.status === 'resolved'
    ? act(replica, () => setStatus(replica, 'open'))
    : resolve(replica);

const assign = (replica, agentId) => {
  if (assigneeValue(replica) === String(agentId ?? '')) return;
  act(replica, () =>
    ConversationApi.assignAgent({
      conversationId: replica.id,
      agentId: agentId ? Number(agentId) : null,
    })
  );
};

const linkTo = replica =>
  frontendURL(
    conversationUrl({
      accountId: route.params.accountId,
      activeInbox: replica.inbox_id,
      id: replica.id,
    })
  );
</script>

<!-- eslint-disable-next-line vue/no-root-v-if -->
<template>
  <span
    v-if="isConsolidated"
    class="relative flex items-center gap-1 min-w-0"
    data-test-id="group-replicas-panel"
  >
    <span>•</span>
    <button
      ref="toggleRef"
      type="button"
      class="underline text-n-slate-11 hover:text-n-slate-12 truncate"
      data-test-id="group-replicas-panel-toggle"
      @click="toggle"
    >
      {{
        t('CONVERSATION.GROUP_REPLICAS.PANEL_TOGGLE', {
          count: replicas.length,
        })
      }}
    </button>
    <TeleportWithDirection>
      <div
        v-if="isOpen"
        :style="panelStyle"
        class="fixed z-50 w-[26rem] max-w-[90vw] max-h-96 overflow-y-auto rounded-xl border border-n-weak bg-n-alpha-3 backdrop-blur-[100px] shadow-lg p-3 flex flex-col gap-2"
        data-test-id="group-replicas-panel-list"
      >
        <span class="text-xs font-medium text-n-slate-12">
          {{ t('CONVERSATION.GROUP_REPLICAS.PANEL_TITLE') }}
        </span>
        <div
          v-for="replica in replicas"
          :key="replica.id"
          class="flex flex-col gap-1 rounded-lg border border-n-weak p-2"
          :data-test-id="`group-replica-row-${replica.inbox_id}`"
        >
          <div class="flex items-center justify-between gap-2 min-w-0">
            <router-link
              :to="linkTo(replica)"
              class="truncate text-sm text-n-slate-12 hover:underline"
              :title="t('CONVERSATION.GROUP_REPLICAS.OPEN_IN_INBOX')"
            >
              {{ replica.inbox_name }}
            </router-link>
            <span
              class="shrink-0 text-xs text-n-slate-11"
              :data-test-id="`group-replica-status-${replica.inbox_id}`"
            >
              {{ statusLabel(replica.status) }}
            </span>
          </div>
          <span
            v-if="!replica.reply_open"
            class="text-xs text-n-slate-10"
            :data-test-id="`group-replica-closed-${replica.inbox_id}`"
          >
            {{ replyClosedLabel(replica) }}
          </span>
          <div class="flex items-center gap-2">
            <Select
              :model-value="assigneeValue(replica)"
              :options="agentOptions(replica)"
              :aria-label="t('CONVERSATION.GROUP_REPLICAS.ASSIGNEE')"
              :disabled="busyId === replica.id"
              class="flex-1 min-w-0"
              :data-test-id="`group-replica-assignee-${replica.inbox_id}`"
              @update:model-value="value => assign(replica, value)"
            />
            <button
              type="button"
              class="shrink-0 rounded-lg border border-n-weak px-2 py-1 text-xs text-n-slate-12 hover:bg-n-alpha-2 disabled:opacity-50"
              :disabled="busyId === replica.id"
              :data-test-id="`group-replica-toggle-${replica.inbox_id}`"
              @click="toggleStatus(replica)"
            >
              {{
                replica.status === 'resolved'
                  ? t('CONVERSATION.GROUP_REPLICAS.REOPEN')
                  : t('CONVERSATION.GROUP_REPLICAS.RESOLVE')
              }}
            </button>
          </div>
        </div>
      </div>
    </TeleportWithDirection>
    <ConversationResolveAttributesModal
      ref="resolveAttributesModalRef"
      @submit="resolveWithAttributes"
    />
  </span>
</template>
