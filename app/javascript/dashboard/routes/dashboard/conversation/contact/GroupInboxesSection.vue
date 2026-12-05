<script setup>
import { onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useAlert } from 'dashboard/composables';
import { emitter } from 'shared/helpers/mitt';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';
import ConfirmButton from 'dashboard/components-next/button/ConfirmButton.vue';
import NextButton from 'dashboard/components-next/button/Button.vue';

// Which of the account's numbers are in this group, and which one holds its conversation.
// Moving the group moves the conversation; hiding resolves it and files nothing until it is
// shown again from an inbox's Groups tab. Agents can reply through any of these numbers from
// the conversation (GroupSendAsPicker).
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
    // The composer's send-as picker lists the member inboxes of the same group.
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

const hideGroup = () =>
  run(
    () => WhatsappGroupsAPI.hideGroup(props.contactId),
    t('GROUP.OWNERSHIP.HIDDEN')
  );

// A number that left the group can no longer reply there, so it cannot be made the owner.
const roleOf = inbox => {
  if (inbox.left) return t('GROUP.OWNERSHIP.LEFT');
  if (inbox.role === 'owner') return t('GROUP.OWNERSHIP.OWNER');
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
        <NextButton
          v-if="isAdmin && inbox.role !== 'owner' && !inbox.left"
          xs
          faded
          slate
          :label="t('GROUP.OWNERSHIP.MAKE_OWNER')"
          :disabled="busy"
          data-testid="group-inbox-make-owner"
          @click="makeOwner(inbox)"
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
