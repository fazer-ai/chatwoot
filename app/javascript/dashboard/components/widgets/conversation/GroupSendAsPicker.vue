<script setup>
import { computed, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useStore } from 'vuex';
import { useMapGetter } from 'dashboard/composables/store';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';
import Select from 'dashboard/components-next/select/Select.vue';
import { isProviderOffline } from 'dashboard/helper/whatsapp';
import { setGroupPerspective } from 'dashboard/helper/groupPerspective';

// Which number a message in a WhatsApp group goes out through. The group's conversation is kept
// in a hidden inbox with no number (Whatsapp::Groups::SystemInbox on the server), so every message
// names one: any inbox the group is on in, whose number is still in it, that the agent has access
// to (Whatsapp::Groups::SendAs). With a single such inbox it is used with no picker, with more than
// one the picker shows, the oldest first. With none the composer sends nothing and the server says
// why. The pick only chooses the number the next reply leaves through (dashboard/helper/groupPerspective): it never moves a message in the thread.
const props = defineProps({
  contactId: { type: Number, default: null },
  conversationId: { type: Number, required: true },
  // The inboxes the conversation is seen through, pushed with every change of where the group
  // is on: the numbers it can be sent as are read again when they change.
  audienceInboxIds: { type: Array, default: () => [] },
});

// Said once the agent's numbers in the group are known, so the composer can tell "none" from
// "not read yet".
const emit = defineEmits(['resolved']);
// The inbox the message is sent as, null while the agent has none in the group.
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
// A refresh for the same group keeps the rows it has until the answer arrives, so the pick is not
// dropped meanwhile.
const fetchMemberships = async ({ clear = false } = {}) => {
  latestRequest += 1;
  const request = latestRequest;
  if (clear) memberships.value = [];
  if (!props.contactId) {
    emit('resolved');
    return;
  }
  try {
    const { data } = await WhatsappGroupsAPI.groupInboxes(props.contactId);
    if (request === latestRequest) memberships.value = data.payload;
  } catch {
    if (request === latestRequest) memberships.value = [];
  }
  if (request === latestRequest) emit('resolved');
};

// The inboxes the group is on in that the agent sees, whose number is still in it and whose
// provider sends in groups as a member.
const sendable = computed(() =>
  memberships.value.filter(row => row.shown && !row.left && row.can_send_as)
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

// The number messages leave through: the pick while it is still offered, else the first one.
const effectiveInboxId = computed(() => {
  const ids = sendable.value.map(row => row.inbox_id);
  if (modelValue.value && ids.includes(modelValue.value)) {
    return modelValue.value;
  }
  return ids[0] ?? null;
});

const selected = computed({
  get: () =>
    effectiveInboxId.value === null ? '' : String(effectiveInboxId.value),
  set: value => {
    modelValue.value = Number(value) || null;
  },
});

// The composer always sends the number in effect, so a pick that is no longer offered gives way
// to the first one, and an agent with a single number sends through it without picking.
watch(
  effectiveInboxId,
  id => {
    if (modelValue.value !== id) modelValue.value = id;
  },
  { immediate: true }
);

watch(effectiveInboxId, id => setGroupPerspective(props.conversationId, id), {
  immediate: true,
});

watch(
  () => props.contactId,
  () => {
    modelValue.value = null;
    fetchMemberships({ clear: true });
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
