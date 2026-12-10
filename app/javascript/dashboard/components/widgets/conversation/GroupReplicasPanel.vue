<script setup>
import { computed, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute } from 'vue-router';
import { useStore } from 'vuex';
import { useAlert } from 'dashboard/composables';
import { useMapGetter } from 'dashboard/composables/store';
import ConversationApi from 'dashboard/api/inbox/conversation';
import { conversationUrl, frontendURL } from 'dashboard/helper/URLHelper';
import Select from 'dashboard/components-next/select/Select.vue';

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
const agents = useMapGetter('agents/getAgents');

const replicas = computed(() => props.chat.consolidatedReplicas || []);
const isConsolidated = computed(() => replicas.value.length > 1);
const isOpen = ref(false);
const busyId = ref(null);
let latestAsk = 0;

const load = async ({ markSeen = false } = {}) => {
  latestAsk += 1;
  const ask = latestAsk;
  const id = props.chat.id;
  let found = [];
  try {
    found = await store.dispatch('fetchGroupReplicas', id);
  } catch {
    found = [];
  }
  if (ask !== latestAsk || !markSeen || found.length < 2) return;
  store
    .dispatch('markGroupReplicasSeen', {
      id,
      replicaIds: found.map(replica => replica.id),
    })
    .catch(() => {});
};

watch(
  () => props.chat.id,
  () => {
    isOpen.value = false;
    load({ markSeen: true });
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

const agentOptions = computed(() => [
  { value: '', label: t('CONVERSATION.GROUP_REPLICAS.UNASSIGNED') },
  ...(agents.value || []).map(agent => ({
    value: String(agent.id),
    label: agent.available_name || agent.name,
  })),
]);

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

const toggleStatus = replica =>
  act(replica, () =>
    ConversationApi.toggleStatus({
      conversationId: replica.id,
      status: replica.status === 'resolved' ? 'open' : 'resolved',
    })
  );

const assign = (replica, agentId) => {
  if (String(replica.assignee?.id ?? '') === String(agentId ?? '')) return;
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
      type="button"
      class="underline text-n-slate-11 hover:text-n-slate-12 truncate"
      data-test-id="group-replicas-panel-toggle"
      @click="isOpen = !isOpen"
    >
      {{
        t('CONVERSATION.GROUP_REPLICAS.PANEL_TOGGLE', {
          count: replicas.length,
        })
      }}
    </button>
    <div
      v-if="isOpen"
      class="absolute z-50 top-6 ltr:left-0 rtl:right-0 w-[26rem] max-w-[90vw] max-h-96 overflow-y-auto rounded-xl border border-n-weak bg-n-alpha-3 backdrop-blur-[100px] shadow-lg p-3 flex flex-col gap-2"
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
        <span v-if="!replica.reply_open" class="text-xs text-n-slate-10">
          {{ t('CONVERSATION.GROUP_REPLICAS.NUMBER_LEFT') }}
        </span>
        <div class="flex items-center gap-2">
          <Select
            :model-value="String(replica.assignee?.id ?? '')"
            :options="agentOptions"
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
  </span>
</template>
