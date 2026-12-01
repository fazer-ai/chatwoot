<script setup>
import { onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useAlert } from 'dashboard/composables';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';
import NextButton from 'dashboard/components-next/button/Button.vue';
import ConfirmButton from 'dashboard/components-next/button/ConfirmButton.vue';

// Which of the account's numbers are in this group, and which one holds its conversation.
// Moving the ownership moves the conversation; hiding resolves it and files nothing until
// an owner is picked again from an inbox's Groups tab.
const props = defineProps({
  contactId: { type: Number, required: true },
  isAdmin: { type: Boolean, default: false },
});

const { t } = useI18n();
const inboxes = ref([]);
const busy = ref(false);

const fetchInboxes = async () => {
  try {
    const { data } = await WhatsappGroupsAPI.groupInboxes(props.contactId);
    inboxes.value = data.payload;
  } catch {
    inboxes.value = [];
  }
};

const run = async (request, success) => {
  busy.value = true;
  try {
    await request();
    useAlert(success);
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

onMounted(fetchInboxes);
watch(() => props.contactId, fetchInboxes);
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
            {{
              inbox.role === 'owner'
                ? t('GROUP.OWNERSHIP.OWNER')
                : t('GROUP.OWNERSHIP.MEMBER')
            }}
          </span>
        </span>
        <NextButton
          v-if="isAdmin && inbox.role !== 'owner'"
          xs
          faded
          :label="t('GROUP.OWNERSHIP.MAKE_OWNER')"
          :disabled="busy"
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
