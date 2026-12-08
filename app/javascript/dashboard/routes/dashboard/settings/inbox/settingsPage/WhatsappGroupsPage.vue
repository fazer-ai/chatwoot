<script setup>
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue';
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
import Input from 'dashboard/components-next/input/Input.vue';
import TabBar from 'dashboard/components-next/tabbar/TabBar.vue';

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
// The groups whose switch is being saved. More than one can be at once.
const savingIds = ref(new Set());
const savingAutoShow = ref(false);
const hasMore = ref(false);
// Found by name on the server, and narrowed to the groups on here.
const search = ref('');
const onlyShown = ref(false);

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

const query = () => ({
  search: search.value.trim(),
  onlyShown: onlyShown.value,
});

// Each search or filter reads the list from its first page again, and an answer to one that was
// replaced since is dropped, so a slow answer never overwrites a newer one.
let listRequest = 0;

const fetchGroups = async () => {
  listRequest += 1;
  const current = listRequest;
  isLoading.value = true;
  try {
    const { data } = await WhatsappGroupsAPI.inboxGroups(props.inbox.id, {
      offset: 0,
      ...query(),
    });
    if (current !== listRequest) return;
    groups.value = [...data.payload];
    hasMore.value = data.meta?.has_more ?? false;
  } catch {
    if (current === listRequest) {
      useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.LOAD_ERROR'));
    }
  } finally {
    if (current === listRequest) isLoading.value = false;
  }
};

// Groups turned off under the "On" filter whose save is still on its way: their rows are gone here
// but the server still counts them.
const droppingIds = new Set();

// The next page starts after the rows the server still lists in front of it: those on screen, plus
// the ones dropped here whose save has not landed yet.
const loadMore = async () => {
  const current = listRequest;
  isLoadingMore.value = true;
  try {
    const { data } = await WhatsappGroupsAPI.inboxGroups(props.inbox.id, {
      offset: groups.value.length + droppingIds.size,
      ...query(),
    });
    if (current !== listRequest) return;
    // A group that moved up a page since (new activity) is already listed, and one being dropped
    // stays out.
    const listed = new Set([
      ...groups.value.map(group => group.contact_id),
      ...droppingIds,
    ]);
    groups.value = [
      ...groups.value,
      ...data.payload.filter(group => !listed.has(group.contact_id)),
    ];
    hasMore.value = data.meta?.has_more ?? false;
  } catch {
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.LOAD_ERROR'));
  } finally {
    isLoadingMore.value = false;
  }
};

const SEARCH_DELAY = 300;
let searchTimer = null;
watch(search, () => {
  clearTimeout(searchTimer);
  searchTimer = setTimeout(fetchGroups, SEARCH_DELAY);
});
onBeforeUnmount(() => clearTimeout(searchTimer));

const filterTabs = computed(() => [
  { key: 'all', label: t('INBOX_MGMT.WHATSAPP_GROUPS.FILTER.ALL') },
  { key: 'shown', label: t('INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN') },
]);

const setFilter = tab => {
  const shown = tab.key === 'shown';
  if (shown === onlyShown.value) return;
  onlyShown.value = shown;
  fetchGroups();
};

// Puts what the server answered for one group in its row, where it is. A group the number left
// since is no longer listed.
const replaceRow = row => {
  const index = groups.value.findIndex(
    group => group.contact_id === row.contact_id
  );
  if (index === -1) return;
  if (row.left) {
    groups.value.splice(index, 1);
    return;
  }
  groups.value[index] = { ...groups.value[index], ...row };
};

const isSaving = group => savingIds.value.has(group.contact_id);

// Under "On", a group turned off no longer belongs to the list: its row goes at once and the others
// stay where they are. A failure puts it back where it was, while the same list is still shown.
const dropRow = contactId => {
  const index = groups.value.findIndex(group => group.contact_id === contactId);
  if (index === -1) return null;
  const [row] = groups.value.splice(index, 1);
  return { row, index };
};

// The switch moves at once and, but for a group turned off under "On", the row stays where it is:
// only that row changes, with what the server answered. A failure puts the switch back.
const setShown = async (group, shown, message) => {
  const contactId = group.contact_id;
  const previous = group.shown;
  const current = listRequest;
  const dropped = onlyShown.value && !shown ? dropRow(contactId) : null;
  if (dropped) droppingIds.add(contactId);
  else replaceRow({ contact_id: contactId, shown });
  savingIds.value.add(contactId);
  try {
    const { data } = await WhatsappGroupsAPI.setGroupShown(
      props.inbox.id,
      contactId,
      shown
    );
    if (!dropped && data?.payload?.contact_id === contactId) {
      replaceRow(data.payload);
    }
    useAlert(message);
  } catch {
    if (dropped && current === listRequest) {
      groups.value.splice(dropped.index, 0, {
        ...dropped.row,
        shown: previous,
      });
    } else if (!dropped) {
      replaceRow({ contact_id: contactId, shown: previous });
    }
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.SAVE_ERROR'));
  } finally {
    droppingIds.delete(contactId);
    savingIds.value.delete(contactId);
  }
};

// Reads one group again, for its row only. Under "On", a group the modal turned off here (turning
// it off everywhere does) leaves the list like one turned off on its own switch.
const refreshRow = async contactId => {
  try {
    const { data } = await WhatsappGroupsAPI.inboxGroup(
      props.inbox.id,
      contactId
    );
    if (onlyShown.value && !data.payload.shown) dropRow(contactId);
    else replaceRow(data.payload);
  } catch {
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.LOAD_ERROR'));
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

// Changes made in the modal that are still being saved: the row is read again only after them.
const pendingElsewhere = new Set();

// The group's row in the list follows what the modal saved right away, so its count is right the
// moment the modal closes. Reading the row again on close (refreshRow) then settles what this
// cannot know, such as other inboxes changed meanwhile.
const countElsewhere = (contactId, inbox, shown) => {
  const index = groups.value.findIndex(group => group.contact_id === contactId);
  if (index === -1) return;
  const current = groups.value[index];
  const others = current.shown_elsewhere.filter(other => other.id !== inbox.id);
  const { id, name, phone_number: phoneNumber } = inbox;
  groups.value[index] = {
    ...current,
    shown_elsewhere_count: Math.max(
      current.shown_elsewhere_count + (shown ? 1 : -1),
      0
    ),
    shown_elsewhere: shown
      ? [...others, { id, name, phone_number: phoneNumber }]
      : others,
  };
};

const saveElsewhere = async (row, shown) => {
  const group = elsewhereGroup.value;
  savingElsewhereId.value = row.id;
  try {
    await WhatsappGroupsAPI.setGroupShown(row.id, group.contact_id, shown);
    if (row.shown !== shown) countElsewhere(group.contact_id, row, shown);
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
    // Off everywhere, this inbox included.
    if (onlyShown.value) dropRow(group.contact_id);
    else {
      replaceRow({
        contact_id: group.contact_id,
        shown: false,
        shown_elsewhere_count: 0,
        shown_elsewhere: [],
      });
    }
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.ELSEWHERE.DISABLED_ALL'));
    elsewhereDialog.value?.close();
  } catch {
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.SAVE_ERROR'));
  } finally {
    disablingAll.value = false;
  }
};

// The group's row is read again when the modal closes, so its count and its switch follow what
// changed in it, and the rest of the list stays as it is.
const onElsewhereClosed = async () => {
  const group = elsewhereGroup.value;
  elsewhereGroup.value = null;
  elsewhereRows.value = [];
  await Promise.allSettled([...pendingElsewhere]);
  if (group) await refreshRow(group.contact_id);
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

const isFiltered = computed(() => !!query().search || onlyShown.value);
// "Loading" only stands in for a list there is not yet: a search or a filter keeps the rows on
// screen until the answer replaces them.
const isFirstLoad = computed(
  () => isLoading.value && groups.value.length === 0
);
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
      <div class="flex flex-wrap items-center gap-3 mb-2">
        <div class="flex-1 min-w-48" data-testid="whatsapp-groups-search">
          <Input
            v-model="search"
            type="search"
            size="sm"
            :placeholder="t('INBOX_MGMT.WHATSAPP_GROUPS.SEARCH_PLACEHOLDER')"
            :aria-label="t('INBOX_MGMT.WHATSAPP_GROUPS.SEARCH_PLACEHOLDER')"
          />
        </div>
        <div data-testid="whatsapp-groups-filter">
          <TabBar
            :tabs="filterTabs"
            :initial-active-tab="onlyShown ? 1 : 0"
            @tab-changed="setFilter"
          />
        </div>
      </div>
      <p v-if="isFirstLoad" class="text-sm text-n-slate-11">
        {{ t('INBOX_MGMT.WHATSAPP_GROUPS.LOADING') }}
      </p>
      <p v-else-if="isEmpty" class="text-sm text-n-slate-11">
        {{
          isFiltered
            ? t('INBOX_MGMT.WHATSAPP_GROUPS.NO_MATCH')
            : t('INBOX_MGMT.WHATSAPP_GROUPS.EMPTY')
        }}
      </p>
      <ul
        v-else
        class="flex flex-col divide-y divide-n-weak transition-opacity"
        :class="{ 'opacity-60': isLoading }"
        :aria-busy="isLoading"
      >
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
            v-if="group.shown_elsewhere_count > 0"
            type="button"
            class="text-xs underline text-n-slate-11 hover:text-n-slate-12"
            data-testid="whatsapp-group-also-in"
            :data-count="group.shown_elsewhere_count"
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
              :disabled="!isAdmin || isSaving(group)"
              :aria-label="
                t('INBOX_MGMT.WHATSAPP_GROUPS.SHOW_ARIA', {
                  groupName: group.name,
                })
              "
              @update:model-value="shown => toggleShown(group, shown)"
            />
          </label>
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
