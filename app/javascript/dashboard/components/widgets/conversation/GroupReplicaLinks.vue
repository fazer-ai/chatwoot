<script setup>
import { ref, watch } from 'vue';
import { useRoute } from 'vue-router';
import ConversationApi from 'dashboard/api/inbox/conversation';
import { conversationUrl, frontendURL } from 'dashboard/helper/URLHelper';

// The same WhatsApp group's conversations in the other inboxes this user may open
// (Whatsapp::Groups::Replicas on the server): one link per inbox.
const props = defineProps({
  conversationId: {
    type: [Number, String],
    required: true,
  },
});

const route = useRoute();
const replicas = ref([]);
let latestAsk = 0;

const load = async id => {
  latestAsk += 1;
  const ask = latestAsk;
  // The previous conversation's links never show under this one's name.
  replicas.value = [];
  let found = [];
  try {
    const { data } = await ConversationApi.getGroupReplicas(id);
    found = data?.replicas || [];
  } catch {
    found = [];
  }
  if (ask === latestAsk) replicas.value = found;
};

watch(
  () => [route.params.accountId, props.conversationId],
  ([, id]) => load(id),
  { immediate: true }
);

const linkTo = replica =>
  frontendURL(
    conversationUrl({ accountId: route.params.accountId, id: replica.id })
  );
</script>

<template>
  <span
    v-if="replicas.length"
    class="flex items-center gap-1 min-w-0 truncate"
    data-test-id="group-replica-links"
  >
    <span>•</span>
    <span class="shrink-0">{{
      $t('CONVERSATION.GROUP_REPLICAS.ALSO_IN')
    }}</span>
    <template v-for="(replica, index) in replicas" :key="replica.id">
      <router-link
        :to="linkTo(replica)"
        class="truncate text-n-slate-11 hover:text-n-slate-12 underline"
        :data-test-id="`group-replica-link-${replica.inbox_id}`"
      >
        {{ replica.inbox_name }}
      </router-link>
      <span v-if="index < replicas.length - 1">,</span>
    </template>
  </span>
</template>
