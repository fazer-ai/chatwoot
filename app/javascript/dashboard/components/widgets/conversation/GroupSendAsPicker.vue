<script setup>
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useStore } from 'vuex';
import { useMapGetter } from 'dashboard/composables/store';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';
import Select from 'dashboard/components-next/select/Select.vue';
import { isProviderOffline } from 'dashboard/helper/whatsapp';
import { emitter } from 'shared/helpers/mitt';
import { BUS_EVENTS } from 'shared/constants/busEvents';

// Which number a reply in a WhatsApp group goes out through. The conversation lives in the
// inbox that shows the group, which is the default; any other inbox whose number is in the
// group can also send there, with nothing to set up, and the message stays in this
// conversation (Whatsapp::Groups::SendAs on the server). Only the inboxes the agent has access
// to are listed, which is what the server lists to them.
const props = defineProps({
  contactId: { type: Number, default: null },
  ownerInboxId: { type: Number, required: true },
});

const modelValue = defineModel({ type: Number, default: null });

const { t } = useI18n();
const store = useStore();
const memberships = ref([]);
const globalConfig = useMapGetter('globalConfig/get');
// Shown in every group conversation while groups are on, even with the conversation's own
// inbox as the only choice, so the agent always sees which number the reply leaves through.
const groupsEnabled = computed(
  () => !!globalConfig.value?.baileysWhatsappGroupsEnabled
);

const inboxOf = id => store.getters['inboxes/getInbox'](id) || {};
// An inbox whose connection state is not known is not called offline.
const offline = id => {
  const connection = inboxOf(id).provider_connection;
  return !!connection?.connection && isProviderOffline(connection);
};

// Only the latest request's answer is applied: one for a group the composer moved away from,
// or overtaken by a refresh of the same group, is dropped. A refresh that fails keeps what the
// picker had, the pick included, since nothing showed that the picked inbox left the group.
let latestRequest = 0;
const fetchMemberships = async ({ refresh = false } = {}) => {
  latestRequest += 1;
  const request = latestRequest;
  const contactId = props.contactId;
  if (!refresh) {
    memberships.value = [];
    modelValue.value = null;
  }
  if (!contactId) return;
  try {
    const { data } = await WhatsappGroupsAPI.groupInboxes(contactId);
    if (request === latestRequest) memberships.value = data.payload;
  } catch {
    if (request === latestRequest && !refresh) memberships.value = [];
  }
};

// A provider that cannot send under the reserved id is never offered.
const memberInboxes = computed(() =>
  memberships.value.filter(
    row => row.can_send_as && !row.left && row.inbox_id !== props.ownerInboxId
  )
);

const labelOf = (id, name) =>
  offline(id)
    ? t('CONVERSATION.GROUP_SEND_AS.DISCONNECTED', { inboxName: name })
    : name;

// The conversation's own inbox first and selected by default. A member inbox that is offline
// is listed but cannot be picked: its number would not send.
const options = computed(() => [
  {
    value: '',
    label: labelOf(props.ownerInboxId, inboxOf(props.ownerInboxId).name),
  },
  ...memberInboxes.value.map(row => ({
    value: String(row.inbox_id),
    label: labelOf(row.inbox_id, row.inbox_name),
    disabled: offline(row.inbox_id),
  })),
]);

const selected = computed({
  get: () => (modelValue.value ? String(modelValue.value) : ''),
  set: value => {
    modelValue.value = value ? Number(value) : null;
  },
});

watch(memberInboxes, rows => {
  if (
    modelValue.value &&
    !rows.some(row => row.inbox_id === modelValue.value)
  ) {
    modelValue.value = null;
  }
});

// The group moved, or was hidden, from the group panel of this same group.
const onRolesChanged = contactId => {
  if (contactId === props.contactId) fetchMemberships({ refresh: true });
};

watch(
  () => props.contactId,
  () => fetchMemberships(),
  { immediate: true }
);
onMounted(() =>
  emitter.on(BUS_EVENTS.GROUP_INBOX_ROLES_CHANGED, onRolesChanged)
);
onBeforeUnmount(() =>
  emitter.off(BUS_EVENTS.GROUP_INBOX_ROLES_CHANGED, onRolesChanged)
);
</script>

<!-- eslint-disable-next-line vue/no-root-v-if -->
<template>
  <div
    v-if="groupsEnabled"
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
