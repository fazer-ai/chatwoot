<script setup>
import { computed, onMounted, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { useAlert } from 'dashboard/composables';
import { useAdmin } from 'dashboard/composables/useAdmin';
import { dynamicTime } from 'shared/helpers/timeHelper';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';
import SettingsSection from 'dashboard/components/SettingsSection.vue';
import Avatar from 'next/avatar/Avatar.vue';
import NextButton from 'dashboard/components-next/button/Button.vue';

// The WhatsApp groups this inbox's number is in. A group is hidden until an inbox is made
// its owner; then the group is one conversation there, fed by every number that is in it.
const props = defineProps({
  inbox: { type: Object, required: true },
});

const { t } = useI18n();
const { isAdmin } = useAdmin();

const groups = ref([]);
const isLoading = ref(false);
const savingId = ref(null);

const fetchGroups = async () => {
  isLoading.value = true;
  try {
    const { data } = await WhatsappGroupsAPI.inboxGroups(props.inbox.id);
    groups.value = data.payload;
  } catch {
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.LOAD_ERROR'));
  } finally {
    isLoading.value = false;
  }
};

const setRole = async (group, role) => {
  savingId.value = group.contact_id;
  try {
    await WhatsappGroupsAPI.setInboxGroupRole(
      props.inbox.id,
      group.contact_id,
      role
    );
    useAlert(
      role === 'owner'
        ? t('INBOX_MGMT.WHATSAPP_GROUPS.OWNED')
        : t('INBOX_MGMT.WHATSAPP_GROUPS.HIDDEN')
    );
    await fetchGroups();
  } catch {
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.SAVE_ERROR'));
  } finally {
    savingId.value = null;
  }
};

const statusOf = group => {
  if (group.role === 'owner')
    return t('INBOX_MGMT.WHATSAPP_GROUPS.STATUS.OWNER');
  if (group.owner_inbox) {
    return t('INBOX_MGMT.WHATSAPP_GROUPS.STATUS.OWNED_BY', {
      inboxName: group.owner_inbox.name,
    });
  }
  return t('INBOX_MGMT.WHATSAPP_GROUPS.STATUS.HIDDEN');
};

const SEPARATOR = ' · ';

const detailsOf = group => {
  const details = [];
  if (group.size) {
    details.push(
      t('INBOX_MGMT.WHATSAPP_GROUPS.MEMBERS', { count: group.size })
    );
  }
  if (group.last_activity_at) {
    details.push(
      t('INBOX_MGMT.WHATSAPP_GROUPS.LAST_ACTIVITY', {
        time: dynamicTime(group.last_activity_at),
      })
    );
  }
  details.push(statusOf(group));
  return details.join(SEPARATOR);
};

const isEmpty = computed(() => !isLoading.value && groups.value.length === 0);

onMounted(fetchGroups);
</script>

<template>
  <div class="mx-6 max-w-4xl">
    <SettingsSection
      :title="t('INBOX_MGMT.WHATSAPP_GROUPS.TITLE')"
      :sub-title="t('INBOX_MGMT.WHATSAPP_GROUPS.DESCRIPTION')"
      :show-border="false"
    >
      <p v-if="isLoading" class="text-sm text-n-slate-11">
        {{ t('INBOX_MGMT.WHATSAPP_GROUPS.LOADING') }}
      </p>
      <p v-else-if="isEmpty" class="text-sm text-n-slate-11">
        {{ t('INBOX_MGMT.WHATSAPP_GROUPS.EMPTY') }}
      </p>
      <ul v-else class="flex flex-col divide-y divide-n-weak">
        <li
          v-for="group in groups"
          :key="group.contact_id"
          class="flex items-center gap-3 py-3"
          data-testid="whatsapp-group-row"
        >
          <Avatar
            :name="group.name"
            :src="group.thumbnail"
            :size="32"
            rounded-full
          />
          <div class="flex flex-col flex-1 min-w-0">
            <span class="text-sm font-medium truncate text-n-slate-12">
              {{ group.name }}
            </span>
            <span class="text-xs text-n-slate-11">
              {{ detailsOf(group) }}
            </span>
          </div>
          <template v-if="isAdmin">
            <NextButton
              v-if="group.role !== 'owner'"
              sm
              faded
              :label="t('INBOX_MGMT.WHATSAPP_GROUPS.MAKE_OWNER')"
              :is-loading="savingId === group.contact_id"
              @click="setRole(group, 'owner')"
            />
            <NextButton
              v-else
              sm
              faded
              ruby
              :label="t('INBOX_MGMT.WHATSAPP_GROUPS.HIDE')"
              :is-loading="savingId === group.contact_id"
              @click="setRole(group, 'hidden')"
            />
          </template>
        </li>
      </ul>
    </SettingsSection>
  </div>
</template>
