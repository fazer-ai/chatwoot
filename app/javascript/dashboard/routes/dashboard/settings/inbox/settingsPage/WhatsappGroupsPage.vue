<script setup>
import { computed, onMounted, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { useStore } from 'vuex';
import { useAlert } from 'dashboard/composables';
import { useAdmin } from 'dashboard/composables/useAdmin';
import { dynamicTime } from 'shared/helpers/timeHelper';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';
import SettingsSection from 'dashboard/components/SettingsSection.vue';
import Avatar from 'next/avatar/Avatar.vue';
import NextButton from 'dashboard/components-next/button/Button.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';

// The WhatsApp groups this inbox's number is in, and whether each one is on here. Each inbox
// turns a group on or off on its own, and the group's one conversation is seen through every
// inbox it is on in (GroupAudience on the server). The other inboxes a group is on in are
// opened in a modal, where each can be turned off, or all of them at once.
const props = defineProps({
  inbox: { type: Object, required: true },
});

const { t } = useI18n();
const store = useStore();
const { isAdmin } = useAdmin();

const groups = ref([]);
const isLoading = ref(false);
const isLoadingMore = ref(false);
const savingId = ref(null);
const savingAutoShow = ref(false);
const page = ref(1);
const hasMore = ref(false);

const elsewhereDialog = ref(null);
// The group the modal is about, and its other inboxes with their state as changed in the modal.
const elsewhereGroup = ref(null);
const elsewhereRows = ref([]);
const savingElsewhereId = ref(null);
const disablingAll = ref(false);

const autoShow = computed(() => !!props.inbox.whatsapp_groups_auto_show);

const setAutoShow = async value => {
  savingAutoShow.value = true;
  try {
    await store.dispatch('inboxes/updateInbox', {
      id: props.inbox.id,
      formData: false,
      whatsapp_groups_auto_show: value,
    });
    useAlert(
      value
        ? t('INBOX_MGMT.WHATSAPP_GROUPS.AUTO_SHOW.ENABLED')
        : t('INBOX_MGMT.WHATSAPP_GROUPS.AUTO_SHOW.DISABLED')
    );
  } catch {
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.SAVE_ERROR'));
  } finally {
    savingAutoShow.value = false;
  }
};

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

const setShown = async (group, shown, message) => {
  savingId.value = group.contact_id;
  try {
    await WhatsappGroupsAPI.setGroupShown(
      props.inbox.id,
      group.contact_id,
      shown
    );
    useAlert(message);
    await fetchGroups();
  } catch {
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.SAVE_ERROR'));
  } finally {
    savingId.value = null;
  }
};

const toggleShown = (group, shown) =>
  setShown(
    group,
    shown,
    shown
      ? t('INBOX_MGMT.WHATSAPP_GROUPS.SHOWN')
      : t('INBOX_MGMT.WHATSAPP_GROUPS.HIDDEN')
  );

const elsewherePhoneId = row => `whatsapp-group-elsewhere-phone-${row.id}`;

const openElsewhere = group => {
  elsewhereGroup.value = group;
  elsewhereRows.value = group.shown_elsewhere.map(inbox => ({
    ...inbox,
    shown: true,
  }));
  elsewhereDialog.value?.open();
};

// The other inboxes the group is on in that the viewer cannot see are only counted.
const notVisibleCount = computed(() => {
  const group = elsewhereGroup.value;
  if (!group) return 0;
  return Math.max(
    group.shown_elsewhere_count - group.shown_elsewhere.length,
    0
  );
});

// Changes made in the modal that are still being saved: the list is read again only after them.
const pendingElsewhere = new Set();

const saveElsewhere = async (row, shown) => {
  const group = elsewhereGroup.value;
  savingElsewhereId.value = row.id;
  try {
    await WhatsappGroupsAPI.setGroupShown(row.id, group.contact_id, shown);
    row.shown = shown;
    const params = { inboxName: row.name };
    useAlert(
      shown
        ? t('INBOX_MGMT.WHATSAPP_GROUPS.ELSEWHERE.SHOWN_IN', params)
        : t('INBOX_MGMT.WHATSAPP_GROUPS.ELSEWHERE.HIDDEN_IN', params)
    );
  } catch {
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.SAVE_ERROR'));
  } finally {
    savingElsewhereId.value = null;
  }
};

const toggleElsewhere = (row, shown) => {
  const saving = saveElsewhere(row, shown);
  pendingElsewhere.add(saving);
  saving.finally(() => pendingElsewhere.delete(saving));
  return saving;
};

// Turns the group off everywhere, this inbox included.
const disableEverywhere = async () => {
  const group = elsewhereGroup.value;
  disablingAll.value = true;
  try {
    await WhatsappGroupsAPI.disableEverywhere(props.inbox.id, group.contact_id);
    elsewhereRows.value = elsewhereRows.value.map(row => ({
      ...row,
      shown: false,
    }));
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.ELSEWHERE.DISABLED_ALL'));
    elsewhereDialog.value?.close();
  } catch {
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.SAVE_ERROR'));
  } finally {
    disablingAll.value = false;
  }
};

// The list is read again when the modal closes, so the counts follow what changed in it.
const onElsewhereClosed = async () => {
  elsewhereGroup.value = null;
  elsewhereRows.value = [];
  await Promise.allSettled([...pendingElsewhere]);
  fetchGroups();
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
      <div
        class="flex items-start gap-3 pb-4 mb-2 border-b border-n-weak"
        data-testid="whatsapp-groups-auto-show"
      >
        <Switch
          id="whatsappGroupsAutoShow"
          :model-value="autoShow"
          :disabled="!isAdmin || savingAutoShow"
          class="mt-0.5"
          @update:model-value="setAutoShow"
        />
        <label for="whatsappGroupsAutoShow" class="flex flex-col gap-0.5">
          <span class="text-sm font-medium text-n-slate-12">
            {{ t('INBOX_MGMT.WHATSAPP_GROUPS.AUTO_SHOW.LABEL') }}
          </span>
          <span class="text-xs text-n-slate-11">
            {{ t('INBOX_MGMT.WHATSAPP_GROUPS.AUTO_SHOW.HELP') }}
          </span>
        </label>
      </div>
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
            <span v-if="detailsOf(group)" class="text-xs text-n-slate-11">
              {{ detailsOf(group) }}
            </span>
          </div>
          <button
            v-if="!group.left && group.shown_elsewhere_count > 0"
            type="button"
            class="text-xs underline text-n-slate-11 hover:text-n-slate-12"
            data-testid="whatsapp-group-also-in"
            @click="openElsewhere(group)"
          >
            {{
              t(
                'INBOX_MGMT.WHATSAPP_GROUPS.ALSO_IN',
                { count: group.shown_elsewhere_count },
                group.shown_elsewhere_count
              )
            }}
          </button>
          <span
            v-if="group.left"
            class="text-xs text-n-slate-11"
            data-testid="whatsapp-group-left"
          >
            {{ t('INBOX_MGMT.WHATSAPP_GROUPS.LEFT') }}
          </span>
          <template v-else>
            <span
              v-if="group.blocked"
              class="text-xs text-n-slate-11"
              data-testid="whatsapp-group-blocked"
            >
              {{ t('INBOX_MGMT.WHATSAPP_GROUPS.BLOCKED') }}
            </span>
            <label
              class="flex items-center gap-2 text-xs text-n-slate-11"
              data-testid="whatsapp-group-shown"
            >
              {{ t('INBOX_MGMT.WHATSAPP_GROUPS.SHOW_LABEL') }}
              <Switch
                :model-value="!!group.shown"
                :disabled="!isAdmin || savingId === group.contact_id"
                :aria-label="
                  t('INBOX_MGMT.WHATSAPP_GROUPS.SHOW_ARIA', {
                    groupName: group.name,
                  })
                "
                @update:model-value="shown => toggleShown(group, shown)"
              />
            </label>
          </template>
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
    <Dialog
      ref="elsewhereDialog"
      :title="
        t('INBOX_MGMT.WHATSAPP_GROUPS.ELSEWHERE.TITLE', {
          groupName: elsewhereGroup?.name || '',
        })
      "
      :description="t('INBOX_MGMT.WHATSAPP_GROUPS.ELSEWHERE.DESCRIPTION')"
      :cancel-button-label="t('INBOX_MGMT.WHATSAPP_GROUPS.ELSEWHERE.CLOSE')"
      :confirm-button-label="
        t('INBOX_MGMT.WHATSAPP_GROUPS.ELSEWHERE.DISABLE_ALL')
      "
      :show-confirm-button="isAdmin"
      :is-loading="disablingAll"
      @confirm="disableEverywhere"
      @close="onElsewhereClosed"
    >
      <ul
        class="flex flex-col divide-y divide-n-weak"
        data-testid="whatsapp-group-elsewhere-list"
      >
        <li
          v-for="row in elsewhereRows"
          :key="row.id"
          class="flex items-center justify-between gap-3 py-2"
          data-testid="whatsapp-group-elsewhere-row"
        >
          <div class="flex flex-col min-w-0">
            <span
              class="text-sm truncate text-n-slate-12"
              data-testid="whatsapp-group-elsewhere-name"
            >
              {{ row.name }}
            </span>
            <!-- A number reads left-to-right whatever the dashboard direction is, and sits at the start of the row. -->
            <span
              v-if="row.phone_number"
              :id="elsewherePhoneId(row)"
              dir="ltr"
              class="self-start max-w-full text-xs truncate text-n-slate-11"
              data-testid="whatsapp-group-elsewhere-phone"
            >
              {{ row.phone_number }}
            </span>
          </div>
          <!-- Two inboxes can share a name: the number is what a screen reader tells them apart by. -->
          <Switch
            :model-value="row.shown"
            :disabled="!isAdmin || savingElsewhereId === row.id"
            :aria-describedby="
              row.phone_number ? elsewherePhoneId(row) : undefined
            "
            :aria-label="
              t('INBOX_MGMT.WHATSAPP_GROUPS.ELSEWHERE.TOGGLE_ARIA', {
                groupName: elsewhereGroup?.name || '',
                inboxName: row.name,
              })
            "
            @update:model-value="shown => toggleElsewhere(row, shown)"
          />
        </li>
      </ul>
      <p
        v-if="notVisibleCount > 0"
        class="mt-2 text-xs text-n-slate-11"
        data-testid="whatsapp-group-elsewhere-hidden-count"
      >
        {{
          t(
            'INBOX_MGMT.WHATSAPP_GROUPS.ELSEWHERE.NOT_VISIBLE',
            { count: notVisibleCount },
            notVisibleCount
          )
        }}
      </p>
    </Dialog>
  </div>
</template>
