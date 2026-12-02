<script setup>
import { onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useAlert } from 'dashboard/composables';
import { emitter } from 'shared/helpers/mitt';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';
import ConfirmButton from 'dashboard/components-next/button/ConfirmButton.vue';
import Select from 'dashboard/components-next/select/Select.vue';

// Which of the account's numbers are in this group, and which one holds its conversation.
// Moving the ownership moves the conversation; hiding resolves it and files nothing until
// an owner is picked again from an inbox's Groups tab. A number set to reply files nothing
// either, but agents can send in the group through it from the owner's conversation.
const props = defineProps({
  contactId: { type: Number, required: true },
  isAdmin: { type: Boolean, default: false },
});

const { t } = useI18n();
const inboxes = ref([]);
const busy = ref(false);

// A response for a group the panel has since moved away from is dropped, so the buttons
// never pair one group's membership with another group's id.
const fetchInboxes = async () => {
  const contactId = props.contactId;
  try {
    const { data } = await WhatsappGroupsAPI.groupInboxes(contactId);
    if (contactId === props.contactId) inboxes.value = data.payload;
  } catch {
    if (contactId === props.contactId) inboxes.value = [];
  }
};

const run = async (request, success) => {
  busy.value = true;
  try {
    await request();
    useAlert(success);
    // The composer's send-as picker lists the reply inboxes of the same group.
    emitter.emit(BUS_EVENTS.GROUP_INBOX_ROLES_CHANGED, props.contactId);
    await fetchInboxes();
  } catch {
    useAlert(t('GROUP.OWNERSHIP.SAVE_ERROR'));
  } finally {
    busy.value = false;
  }
};

const makeOwner = inbox =>
  run(
    () => WhatsappGroupsAPI.makeOwner(props.contactId, inbox.inbox_id),
    t('GROUP.OWNERSHIP.OWNER_CHANGED', { inboxName: inbox.inbox_name })
  );

// Taking reply away is its own operation, never `hidden`: on a row that became the owner
// meanwhile, `hidden` would hide the whole group.
const roleRequest = (inbox, role) =>
  role === 'hidden' && inbox.role === 'reply' ? 'reply_off' : role;

const setRole = (inbox, role) => {
  if (role === inbox.role) return;
  if (role === 'owner') {
    makeOwner(inbox);
    return;
  }
  // Through the inbox's own groups endpoint, which a server without the reply role refuses for
  // `reply` instead of reading it as making the inbox the owner.
  run(
    () =>
      WhatsappGroupsAPI.setInboxGroupRole(
        inbox.inbox_id,
        props.contactId,
        roleRequest(inbox, role)
      ),
    role === 'reply'
      ? t('GROUP.OWNERSHIP.REPLY_SET', { inboxName: inbox.inbox_name })
      : t('GROUP.OWNERSHIP.REPLY_REMOVED', { inboxName: inbox.inbox_name })
  );
};

// The owner row has no picker: hiding the group is the button below. A provider that cannot
// send under the reserved id never takes reply.
const roleOptions = inbox => [
  { value: 'hidden', label: t('GROUP.OWNERSHIP.NOT_SHOWN') },
  { value: 'owner', label: t('GROUP.OWNERSHIP.OWNER') },
  {
    value: 'reply',
    label: t('GROUP.OWNERSHIP.REPLY'),
    disabled: !inbox.can_reply,
  },
];

const hideGroup = () =>
  run(
    () => WhatsappGroupsAPI.hideGroup(props.contactId),
    t('GROUP.OWNERSHIP.HIDDEN')
  );

// A number that left the group can no longer reply there, so it cannot be made the owner.
const roleOf = inbox => {
  if (inbox.left) return t('GROUP.OWNERSHIP.LEFT');
  if (inbox.role === 'owner') return t('GROUP.OWNERSHIP.OWNER');
  if (inbox.role === 'reply') return t('GROUP.OWNERSHIP.REPLY');
  return t('GROUP.OWNERSHIP.NOT_SHOWN');
};

onMounted(fetchInboxes);
watch(
  () => props.contactId,
  () => {
    inboxes.value = [];
    fetchInboxes();
  }
);
</script>

<template>
  <div class="flex flex-col gap-2" data-testid="group-inboxes-section">
    <p class="text-xs text-n-slate-11">
      {{ t('GROUP.OWNERSHIP.DESCRIPTION') }}
    </p>
    <ul class="flex flex-col gap-1">
      <li
        v-for="inbox in inboxes"
        :key="inbox.inbox_id"
        class="flex items-center justify-between gap-2"
      >
        <span class="flex flex-col min-w-0">
          <span class="text-sm truncate text-n-slate-12">
            {{ inbox.inbox_name }}
          </span>
          <span class="text-xs text-n-slate-11">
            {{ roleOf(inbox) }}
          </span>
        </span>
        <Select
          v-if="isAdmin && inbox.role !== 'owner' && !inbox.left"
          :model-value="inbox.role"
          :options="roleOptions(inbox)"
          :disabled="busy"
          :aria-label="
            t('GROUP.OWNERSHIP.ROLE_LABEL', { inboxName: inbox.inbox_name })
          "
          data-testid="group-inbox-role"
          @update:model-value="role => setRole(inbox, role)"
        />
      </li>
    </ul>
    <ConfirmButton
      v-if="isAdmin"
      size="xs"
      variant="faded"
      color="slate"
      class="self-start"
      :label="t('GROUP.OWNERSHIP.HIDE')"
      :confirm-label="t('GROUP.OWNERSHIP.HIDE_CONFIRM')"
      :disabled="busy"
      @click="hideGroup"
    />
  </div>
</template>
