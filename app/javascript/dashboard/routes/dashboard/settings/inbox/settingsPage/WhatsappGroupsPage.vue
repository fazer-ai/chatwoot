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
// opened in a modal, where each can be turned off, or all of them at once. Every group listed
// can also be turned on or off in one action (Whatsapp::Groups::Bulk on the server).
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
// Found by name on the server, and narrowed to the groups on here (`shown`) or off (`hidden`).
const search = ref('');
const filter = ref('all');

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
  filter: filter.value,
});

// Under a filter, a group switched to the other state no longer belongs to the list.
const leavesList = shown =>
  (filter.value === 'shown' && !shown) || (filter.value === 'hidden' && shown);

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

// Groups switched out of the filter whose save is still on its way: their rows are gone here but
// the server still counts them.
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
  { key: 'hidden', label: t('INBOX_MGMT.WHATSAPP_GROUPS.FILTER.HIDDEN') },
]);
const filterIndex = computed(() =>
  Math.max(
    filterTabs.value.findIndex(tab => tab.key === filter.value),
    0
  )
);

const setFilter = tab => {
  if (tab.key === filter.value) return;
  filter.value = tab.key;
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

// Under a filter, a group switched to the other state no longer belongs to the list: its row goes at
// once and the others stay where they are. A failure puts it back where it was, while the same list
// is still shown.
const dropRow = contactId => {
  const index = groups.value.findIndex(group => group.contact_id === contactId);
  if (index === -1) return null;
  const [row] = groups.value.splice(index, 1);
  return { row, index };
};

// The switch moves at once and, but for a group switched out of the filter, the row stays where it is:
// only that row changes, with what the server answered. A failure puts the switch back.
const setShown = async (group, shown, message) => {
  const contactId = group.contact_id;
  const previous = group.shown;
  const current = listRequest;
  const dropped = leavesList(shown) ? dropRow(contactId) : null;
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

// Reads one group again, for its row only. Under a filter, a group the modal turned off here (turning
// it off everywhere does) leaves the list like one switched on its own row.
const refreshRow = async contactId => {
  try {
    const { data } = await WhatsappGroupsAPI.inboxGroup(
      props.inbox.id,
      contactId
    );
    if (leavesList(!!data.payload.shown)) dropRow(contactId);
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
    if (leavesList(false)) dropRow(group.contact_id);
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

const isFiltered = computed(() => !!query().search || filter.value !== 'all');
// "Loading" only stands in for a list there is not yet: a search or a filter keeps the rows on
// screen until the answer replaces them.
const isFirstLoad = computed(
  () => isLoading.value && groups.value.length === 0
);
const isEmpty = computed(() => !isLoading.value && groups.value.length === 0);

// Turning every listed group on or off. The count asked before running is the server's, under the
// same search and filter, and the work runs on the server in the background: the tab reads its
// progress, switches the rows it changed as it goes, and finds it again when the page is opened
// while it is still running.
const bulkDialog = ref(null);
// What the confirmation is about: the target state, the count and the list it was counted for.
const bulkPending = ref(null);
const bulkCounting = ref(false);
const bulkStarting = ref(false);
// The operation being followed, as the server last answered it.
const bulkOperation = ref(null);
// A running action whose job stopped writing is stalled: another can be started over it.
const bulkRunning = computed(
  () =>
    bulkOperation.value?.status === 'running' && !bulkOperation.value?.stalled
);
const BULK_POLL = 1000;
let bulkTimer = null;
// Set when the page goes away, so an answer still on its way schedules nothing and says nothing.
let retired = false;
const schedulePoll = (poll, delay) => {
  clearTimeout(bulkTimer);
  if (!retired) bulkTimer = setTimeout(poll, delay);
};
// The groups of the operation already switched here.
let bulkApplied = new Set();

const applyBulk = operation => {
  (operation.changed_contact_ids || []).forEach(contactId => {
    if (bulkApplied.has(contactId)) return;
    bulkApplied.add(contactId);
    if (leavesList(operation.shown)) dropRow(contactId);
    else replaceRow({ contact_id: contactId, shown: operation.shown });
  });
};

const bulkMessage = operation => {
  const count = operation.changed;
  return operation.shown
    ? t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.DONE_ON', { count }, count)
    : t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.DONE_OFF', { count }, count);
};

// When it ends, the list is read again: the groups it changed may belong to the filter now shown, or
// have left it, beyond the rows on screen, and a list read while it ran may hold the old state.
const endBulk = operation => {
  if (operation.status === 'done') useAlert(bulkMessage(operation));
  fetchGroups();
};

const pollBulk = async () => {
  try {
    const { data } = await WhatsappGroupsAPI.bulkStatus(props.inbox.id);
    if (retired) return;
    // Gone (expired, or never kept): nothing runs any more.
    const operation = data.payload || {
      ...bulkOperation.value,
      status: 'failed',
    };
    if (operation.id !== bulkOperation.value?.id) bulkApplied = new Set();
    bulkOperation.value = operation;
    applyBulk(operation);
    if (operation.status === 'running') {
      schedulePoll(pollBulk, operation.stalled ? BULK_POLL * 5 : BULK_POLL);
    } else endBulk(operation);
  } catch {
    schedulePoll(pollBulk, BULK_POLL * 5);
  }
};

const askBulk = async shown => {
  const scope = query();
  bulkCounting.value = true;
  try {
    const { data } = await WhatsappGroupsAPI.bulkSetShown(props.inbox.id, {
      shown,
      ...scope,
      dryRun: true,
    });
    // A search or filter changed while it was counted: the count is for a list no longer shown.
    const now = query();
    if (retired || now.search !== scope.search || now.filter !== scope.filter) {
      return;
    }
    if (!data.count) {
      useAlert(
        shown
          ? t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.NOTHING_ON')
          : t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.NOTHING_OFF')
      );
      return;
    }
    bulkPending.value = {
      shown,
      count: data.count,
      contactIds: data.contact_ids,
      ...scope,
    };
    bulkDialog.value?.open();
  } catch {
    if (!retired) useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.SAVE_ERROR'));
  } finally {
    bulkCounting.value = false;
  }
};

const runBulk = async () => {
  const pending = bulkPending.value;
  if (!pending) return;
  bulkStarting.value = true;
  try {
    const { data } = await WhatsappGroupsAPI.bulkSetShown(props.inbox.id, {
      shown: pending.shown,
      search: pending.search,
      filter: pending.filter,
      contactIds: pending.contactIds,
    });
    bulkDialog.value?.close();
    if (retired) return;
    bulkApplied = new Set();
    bulkOperation.value = data.payload;
    schedulePoll(pollBulk, BULK_POLL);
  } catch (error) {
    bulkDialog.value?.close();
    if (retired) return;
    useAlert(
      error?.response?.status === 409
        ? t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.ALREADY_RUNNING')
        : t('INBOX_MGMT.WHATSAPP_GROUPS.SAVE_ERROR')
    );
    // Follows the one that runs instead.
    if (error?.response?.status === 409) schedulePoll(pollBulk, 0);
  } finally {
    bulkStarting.value = false;
  }
};

const bulkTitle = computed(() => {
  const pending = bulkPending.value;
  if (!pending) return '';
  const { count } = pending;
  return pending.shown
    ? t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.CONFIRM_ON_TITLE', { count }, count)
    : t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.CONFIRM_OFF_TITLE', { count }, count);
});

const bulkProgress = computed(() => {
  const operation = bulkOperation.value;
  if (!operation) return '';
  const params = {
    changed: operation.changed,
    processed: operation.processed,
    total: operation.total,
  };
  return operation.shown
    ? t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.RUNNING_ON', params)
    : t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.RUNNING_OFF', params);
});

const bulkFailures = computed(() =>
  (bulkOperation.value?.failures || []).map(failure => failure.name)
);

const dismissBulk = () => {
  bulkOperation.value = null;
};

// An operation still running when the page opens is followed again. A finished one is not shown.
const resumeBulk = async () => {
  if (!isAdmin.value) return;
  try {
    const { data } = await WhatsappGroupsAPI.bulkStatus(props.inbox.id);
    if (retired || data.payload?.status !== 'running') return;
    bulkOperation.value = data.payload;
    bulkApplied = new Set(data.payload.changed_contact_ids || []);
    schedulePoll(pollBulk, BULK_POLL);
  } catch {
    // The list works without it.
  }
};

onBeforeUnmount(() => {
  retired = true;
  clearTimeout(bulkTimer);
});

onMounted(() => {
  fetchGroups();
  resumeBulk();
});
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
        <div
          v-if="isAdmin"
          class="flex gap-2"
          data-testid="whatsapp-groups-bulk"
        >
          <NextButton
            sm
            faded
            slate
            data-testid="whatsapp-groups-bulk-on"
            :label="t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.TURN_ON_ALL')"
            :disabled="bulkRunning || bulkCounting"
            @click="askBulk(true)"
          />
          <NextButton
            sm
            faded
            slate
            data-testid="whatsapp-groups-bulk-off"
            :label="t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.TURN_OFF_ALL')"
            :disabled="bulkRunning || bulkCounting"
            @click="askBulk(false)"
          />
        </div>
        <div data-testid="whatsapp-groups-filter">
          <TabBar
            :tabs="filterTabs"
            :initial-active-tab="filterIndex"
            @tab-changed="setFilter"
          />
        </div>
      </div>
      <div
        v-if="bulkOperation"
        class="flex flex-col gap-1 p-3 mb-2 text-sm rounded-lg bg-n-alpha-2 text-n-slate-12"
        role="status"
        data-testid="whatsapp-groups-bulk-status"
        :data-status="bulkOperation.status"
      >
        <div class="flex items-center justify-between gap-3">
          <span
            v-if="bulkOperation.status === 'running'"
            data-testid="whatsapp-groups-bulk-progress"
          >
            {{ bulkProgress }}
            <template v-if="bulkOperation.stalled">
              {{ t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.STALLED') }}
            </template>
          </span>
          <span v-else data-testid="whatsapp-groups-bulk-result">
            {{ bulkMessage(bulkOperation) }}
            <template v-if="bulkOperation.status === 'failed'">
              {{ t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.STOPPED') }}
            </template>
            <template v-else-if="bulkOperation.status === 'superseded'">
              {{ t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.SUPERSEDED') }}
            </template>
          </span>
          <NextButton
            v-if="bulkOperation.status !== 'running'"
            xs
            ghost
            slate
            :label="t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.DISMISS')"
            @click="dismissBulk"
          />
        </div>
        <span
          v-if="bulkFailures.length"
          class="text-xs text-n-ruby-11"
          data-testid="whatsapp-groups-bulk-failures"
        >
          {{ t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.FAILURES') }}
          <span data-testid="whatsapp-groups-bulk-failure-names">
            {{ bulkFailures.join(', ') }}
          </span>
        </span>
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
        v-if="hasMore && !isLoading && !(bulkRunning && filter !== 'all')"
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
    <Dialog
      v-if="isAdmin"
      ref="bulkDialog"
      :title="bulkTitle"
      :description="
        bulkPending?.shown
          ? t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.CONFIRM_ON_DESCRIPTION')
          : t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.CONFIRM_OFF_DESCRIPTION')
      "
      :cancel-button-label="t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.CANCEL')"
      :confirm-button-label="
        bulkPending?.shown
          ? t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.CONFIRM_ON')
          : t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.CONFIRM_OFF')
      "
      :is-loading="bulkStarting"
      data-testid="whatsapp-groups-bulk-dialog"
      @confirm="runBulk"
      @close="bulkPending = null"
    >
      <p
        v-if="
          bulkPending && (bulkPending.search || bulkPending.filter !== 'all')
        "
        class="text-xs text-n-slate-11"
      >
        {{ t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.SCOPE') }}
      </p>
    </Dialog>
  </div>
</template>
