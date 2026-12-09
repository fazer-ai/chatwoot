<script setup>
import { computed, watch, onMounted, onBeforeUnmount } from 'vue';
import { useStore, useMapGetter } from 'dashboard/composables/store';
import { useI18n } from 'vue-i18n';
import ThumbnailGroup from 'dashboard/components/widgets/ThumbnailGroup.vue';
import { HEARTBEAT_MS } from 'dashboard/store/modules/conversationViewers';

const props = defineProps({
  conversationId: {
    type: [Number, String],
    default: null,
  },
});

const { t } = useI18n();
const store = useStore();
const currentUser = useMapGetter('getCurrentUser');

const allViewers = computed(() => {
  if (!props.conversationId) return [];
  return store.getters['conversationViewers/getViewersByConversationId'](
    props.conversationId
  );
});

const otherViewers = computed(() => {
  const selfId = currentUser.value?.id;
  return allViewers.value.filter(user => user.id !== selfId);
});

const thumbnailList = computed(() => otherViewers.value.slice(0, 3));

const viewersLabel = computed(() => {
  const viewers = otherViewers.value;
  if (viewers.length === 0) return '';
  if (viewers.length === 1) {
    return t('CONVERSATION.HEADER.VIEWERS.ONE', { name: viewers[0].name });
  }
  if (viewers.length === 2) {
    return t('CONVERSATION.HEADER.VIEWERS.TWO', {
      name: viewers[0].name,
      name2: viewers[1].name,
    });
  }
  return t('CONVERSATION.HEADER.VIEWERS.MANY', {
    name: viewers[0].name,
    count: viewers.length - 1,
  });
});

let heartbeatTimer = null;
let trackedConversationId = null;
let syncGeneration = 0;

const stopHeartbeat = () => {
  if (heartbeatTimer) {
    clearInterval(heartbeatTimer);
    heartbeatTimer = null;
  }
};

const closePresence = async conversationId => {
  if (!conversationId) return;
  stopHeartbeat();
  await store.dispatch('conversationViewers/updatePresence', {
    conversationId,
    status: 'close',
  });
};

const openPresence = async conversationId => {
  if (!conversationId) return;
  await store.dispatch('conversationViewers/updatePresence', {
    conversationId,
    status: 'open',
  });
  stopHeartbeat();
  heartbeatTimer = setInterval(() => {
    store.dispatch('conversationViewers/updatePresence', {
      conversationId,
      status: 'heartbeat',
    });
  }, HEARTBEAT_MS);
};

const syncPresence = async nextId => {
  syncGeneration += 1;
  const generation = syncGeneration;
  const previousId = trackedConversationId;
  if (previousId && previousId !== nextId) {
    await closePresence(previousId);
    store.dispatch('conversationViewers/clear', {
      conversationId: previousId,
    });
  }
  if (generation !== syncGeneration) return;
  trackedConversationId = nextId || null;
  if (nextId) {
    await openPresence(nextId);
  }
};

const onPageHide = () => {
  if (trackedConversationId) {
    // keepalive close so the peer list drops this tab when the page is closed
    const conversationId = trackedConversationId;
    trackedConversationId = null;
    stopHeartbeat();
    store.dispatch('conversationViewers/updatePresence', {
      conversationId,
      status: 'close',
    });
  }
};

watch(
  () => props.conversationId,
  nextId => {
    syncPresence(nextId ? Number(nextId) : null);
  },
  { immediate: true }
);

onMounted(() => {
  window.addEventListener('pagehide', onPageHide);
});

onBeforeUnmount(() => {
  window.removeEventListener('pagehide', onPageHide);
  if (trackedConversationId) {
    closePresence(trackedConversationId);
    trackedConversationId = null;
  }
});
</script>

<template>
  <div
    v-if="otherViewers.length"
    class="flex items-center gap-2 min-w-0 max-w-xs"
  >
    <ThumbnailGroup :users-list="thumbnailList" :size="20" gap="tight" />
    <span class="truncate text-xs text-n-slate-11" :title="viewersLabel">
      {{ viewersLabel }}
    </span>
  </div>
</template>
