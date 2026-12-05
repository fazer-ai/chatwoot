<script setup>
import { computed, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useStore } from 'vuex';
import { useMapGetter } from 'dashboard/composables/store';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';
import Select from 'dashboard/components-next/select/Select.vue';
import { isProviderOffline } from 'dashboard/helper/whatsapp';
import { setGroupPerspective } from 'dashboard/helper/groupPerspective';

// Which number a reply in a WhatsApp group goes out through: any inbox the group is on in that
// the agent has access to (Whatsapp::Groups::SendAs on the server), the message staying in the
// one conversation. With a single such inbox it is used with no picker; with more than one the
// picker shows, the conversation's own inbox first. The pick is also the number the thread is
// read from (dashboard/helper/groupPerspective).
const props = defineProps({
  contactId: { type: Number, default: null },
  conversationId: { type: Number, required: true },
  ownerInboxId: { type: Number, required: true },
  // The inboxes the conversation is seen through, pushed with every change of where the group
  // is on: the numbers it can be sent as are read again when they change.
  audienceInboxIds: { type: Array, default: () => [] },
});

// The inbox the reply is sent as, null for the conversation's own number.
const modelValue = defineModel({ type: Number, default: null });

const { t } = useI18n();
const store = useStore();
const memberships = ref([]);
const globalConfig = useMapGetter('globalConfig/get');
const groupsEnabled = computed(
  () => !!globalConfig.value?.baileysWhatsappGroupsEnabled
);

const inboxOf = id => store.getters['inboxes/getInbox'](id) || {};
// An inbox whose connection state is not known is not called offline.
const offline = id => {
  const connection = inboxOf(id).provider_connection;
  return !!connection?.connection && isProviderOffline(connection);
};

// Only the latest request's answer is applied: one for a group the composer moved away from is
// dropped.
let latestRequest = 0;
const fetchMemberships = async () => {
  latestRequest += 1;
  const request = latestRequest;
  memberships.value = [];
  if (!props.contactId) return;
  try {
    const { data } = await WhatsappGroupsAPI.groupInboxes(props.contactId);
    if (request === latestRequest) memberships.value = data.payload;
  } catch {
    if (request === latestRequest) memberships.value = [];
  }
};

// The inboxes the group is on in that the agent sees, whose number is still in it. Another
// number is offered only when its provider sends under the reserved id; the conversation's own
// always sends.
const sendable = computed(() => {
  const rows = memberships.value.filter(
    row =>
      row.shown &&
      !row.left &&
      (row.inbox_id === props.ownerInboxId || row.can_send_as)
  );
  const own = rows.filter(row => row.inbox_id === props.ownerInboxId);
  return [...own, ...rows.filter(row => row.inbox_id !== props.ownerInboxId)];
});

const ownSendable = computed(() =>
  sendable.value.some(row => row.inbox_id === props.ownerInboxId)
);

const showPicker = computed(
  () => groupsEnabled.value && sendable.value.length > 1
);

const labelOf = row =>
  offline(row.inbox_id)
    ? t('CONVERSATION.GROUP_SEND_AS.DISCONNECTED', {
        inboxName: row.inbox_name,
      })
    : row.inbox_name;

// An inbox that is offline is listed but cannot be picked: its number would not send.
const options = computed(() =>
  sendable.value.map(row => ({
    value: String(row.inbox_id),
    label: labelOf(row),
    disabled: offline(row.inbox_id),
  }))
);

// The number replies leave through: the pick, else the conversation's own when the agent has
// it, else the first the agent has. The conversation's own number is sent as no pick.
const effectiveInboxId = computed(() => {
  if (modelValue.value) return modelValue.value;
  if (ownSendable.value || !sendable.value.length) return props.ownerInboxId;
  return sendable.value[0].inbox_id;
});

const selected = computed({
  get: () => String(effectiveInboxId.value),
  set: value => {
    const id = Number(value);
    modelValue.value = id === props.ownerInboxId ? null : id;
  },
});

// A pick that is no longer offered falls back to the default, and an agent without the
// conversation's own number sends as their first one without having to pick it.
watch(sendable, rows => {
  if (
    modelValue.value &&
    !rows.some(row => row.inbox_id === modelValue.value)
  ) {
    modelValue.value = null;
  }
  if (!modelValue.value && !ownSendable.value && rows.length) {
    modelValue.value = rows[0].inbox_id;
  }
});

watch(effectiveInboxId, id => setGroupPerspective(props.conversationId, id), {
  immediate: true,
});

watch(
  () => props.contactId,
  () => {
    modelValue.value = null;
    fetchMemberships();
  },
  { immediate: true }
);
watch(
  () => [...props.audienceInboxIds].sort().join(','),
  (now, before) => {
    if (now !== before) fetchMemberships();
  }
);
</script>

<!-- eslint-disable-next-line vue/no-root-v-if -->
<template>
  <div
    v-if="showPicker"
    class="flex items-center gap-2 px-4 pt-2"
    data-testid="group-send-as-picker"
  >
    <span class="text-xs text-n-slate-11">
      {{ t('CONVERSATION.GROUP_SEND_AS.LABEL') }}
    </span>
    <Select
      v-model="selected"
      :options="options"
      :aria-label="t('CONVERSATION.GROUP_SEND_AS.LABEL')"
    />
  </div>
</template>
