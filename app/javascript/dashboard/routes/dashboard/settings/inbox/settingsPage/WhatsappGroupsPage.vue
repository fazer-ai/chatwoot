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
import Select from 'dashboard/components-next/select/Select.vue';

// The WhatsApp groups this inbox's number is in. A group is hidden until an inbox is made
// its owner; then the group is one conversation there, fed by every number that is in it.
// An inbox set to reply files nothing, but agents can send in the group through its number
// from the owner's conversation.
const props = defineProps({
  inbox: { type: Object, required: true },
});

const { t } = useI18n();
const { isAdmin } = useAdmin();

const groups = ref([]);
const isLoading = ref(false);
const isLoadingMore = ref(false);
const savingId = ref(null);
const page = ref(1);
const hasMore = ref(false);

// Pages of the most recently active groups first. A reload after a change asks again for
// every page already shown, so the list does not shrink under the administrator.
const loadPages = async pages => {
  const loaded = [];
  let more = false;
  for (let current = 1; current <= pages; current += 1) {
    // eslint-disable-next-line no-await-in-loop
    const { data } = await WhatsappGroupsAPI.inboxGroups(
      props.inbox.id,
      current
    );
    loaded.push(...data.payload);
    more = data.meta?.has_more ?? false;
    if (!more) break;
  }
  return { loaded, more };
};

const fetchGroups = async () => {
  isLoading.value = true;
  try {
    const { loaded, more } = await loadPages(page.value);
    groups.value = loaded;
    hasMore.value = more;
  } catch {
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.LOAD_ERROR'));
  } finally {
    isLoading.value = false;
  }
};

const loadMore = async () => {
  isLoadingMore.value = true;
  try {
    const { data } = await WhatsappGroupsAPI.inboxGroups(
      props.inbox.id,
      page.value + 1
    );
    page.value += 1;
    groups.value = [...groups.value, ...data.payload];
    hasMore.value = data.meta?.has_more ?? false;
  } catch {
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.LOAD_ERROR'));
  } finally {
    isLoadingMore.value = false;
  }
};

// Hiding the owner hides the group; hiding a reply inbox only stops it from sending there.
const savedMessage = (group, role) => {
  if (role === 'owner') return t('INBOX_MGMT.WHATSAPP_GROUPS.OWNED');
  if (role === 'reply') return t('INBOX_MGMT.WHATSAPP_GROUPS.REPLY_SET');
  return group.role === 'owner'
    ? t('INBOX_MGMT.WHATSAPP_GROUPS.HIDDEN')
    : t('INBOX_MGMT.WHATSAPP_GROUPS.REPLY_REMOVED');
};

const setRole = async (group, role) => {
  savingId.value = group.contact_id;
  try {
    // Taking reply away is its own operation, never `hidden`, which on a row that became the
    // owner meanwhile would hide the whole group.
    await WhatsappGroupsAPI.setInboxGroupRole(
      props.inbox.id,
      group.contact_id,
      role === 'hidden' && group.role === 'reply' ? 'reply_off' : role
    );
    useAlert(savedMessage(group, role));
    await fetchGroups();
  } catch {
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.SAVE_ERROR'));
  } finally {
    savingId.value = null;
  }
};

// A number that left the group can be neither owner nor reply, the owner already sends, and a
// provider that cannot send under the reserved id never takes reply.
const roleOptions = group => [
  { value: 'hidden', label: t('INBOX_MGMT.WHATSAPP_GROUPS.ROLES.HIDDEN') },
  {
    value: 'owner',
    label: t('INBOX_MGMT.WHATSAPP_GROUPS.ROLES.OWNER'),
    disabled: group.left,
  },
  {
    value: 'reply',
    label: t('INBOX_MGMT.WHATSAPP_GROUPS.ROLES.REPLY'),
    disabled: group.left || group.role === 'owner' || !group.can_reply,
  },
];

const onRoleChange = (group, role) => {
  if (role !== group.role) setRole(group, role);
};

const statusOf = group => {
  if (group.left) return t('INBOX_MGMT.WHATSAPP_GROUPS.STATUS.LEFT');
  if (group.role === 'reply')
    return t('INBOX_MGMT.WHATSAPP_GROUPS.STATUS.REPLY');
  if (group.role === 'owner' && group.shown_here !== false)
    return t('INBOX_MGMT.WHATSAPP_GROUPS.STATUS.OWNER');
  if (group.owner_inbox) {
    return t('INBOX_MGMT.WHATSAPP_GROUPS.STATUS.OWNED_BY', {
      inboxName: group.owner_inbox.name,
    });
  }
  if (group.shown_elsewhere)
    return t('INBOX_MGMT.WHATSAPP_GROUPS.STATUS.OWNED_ELSEWHERE');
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
          <Select
            v-if="isAdmin"
            :model-value="group.role"
            :options="roleOptions(group)"
            :disabled="savingId === group.contact_id"
            :aria-label="
              t('INBOX_MGMT.WHATSAPP_GROUPS.ROLE_LABEL', {
                groupName: group.name,
              })
            "
            data-testid="whatsapp-group-role"
            @update:model-value="role => onRoleChange(group, role)"
          />
        </li>
      </ul>
      <NextButton
        v-if="hasMore && !isLoading"
        sm
        faded
        slate
        class="mt-3"
        :label="t('INBOX_MGMT.WHATSAPP_GROUPS.LOAD_MORE')"
        :is-loading="isLoadingMore"
        @click="loadMore"
      />
    </SettingsSection>
  </div>
</template>
