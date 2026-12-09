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
import Checkbox from 'dashboard/components-next/checkbox/Checkbox.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import TabBar from 'dashboard/components-next/tabbar/TabBar.vue';
import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';

// The WhatsApp groups this inbox's number is in, and whether each one is on here, in numbered pages
// with the totals of the search. Each inbox turns a group on or off on its own, and the group's one
// conversation is seen through every inbox it is on in (GroupAudience on the server). The other
// inboxes a group is on in are opened in a modal, where each can be turned off, or all of them at
// once. An administrator can also select groups, a page or a whole search, and turn them on or off
// in one action (Whatsapp::Groups::Bulk on the server).
const props = defineProps({
  inbox: { type: Object, required: true },
});

const { t } = useI18n();
const store = useStore();
const { isAdmin } = useAdmin();

const PER_PAGE = 25;

const groups = ref([]);
const isLoading = ref(false);
// The groups whose switch is being saved. More than one can be at once.
const savingIds = ref(new Set());
const savingAutoShow = ref(false);
// Found by name on the server among every group of the inbox, and narrowed to those on here.
const search = ref('');
const onlyShown = ref(false);
const page = ref(1);
// The totals of the search as the server last counted them: every group, and those on here.
const total = ref(0);
const shownTotal = ref(0);
// The number of groups of the list shown, which the pages are counted from. It changes only when
// the list is read again, so a group switched on its row never moves the pages under it.
const listTotal = ref(0);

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

// The groups checked by hand on the page shown, by contact id, or every group of the search
// (`allSelected`), which the server reads when the action starts. A new page, search or filter
// clears it.
const selectedIds = ref(new Set());
const allSelected = ref(false);
const clearSelection = () => {
  selectedIds.value = new Set();
  allSelected.value = false;
};

// Each read of the list answers for the page, search and filter it was asked for, and an answer to
// one that was replaced since is dropped, so a slow answer never overwrites a newer one.
let listRequest = 0;
// The page, search and filter the rows on screen belong to. Selecting and acting wait until they
// are those asked for: a page that failed to load, or a search still being typed or read, would
// otherwise act on rows the admin is no longer looking for.
const shownScope = ref(null);
const requestedScope = () => ({ page: page.value, ...query() });
const sameScope = (a, b) => JSON.stringify(a) === JSON.stringify(b);

// The answer is stamped with the page, search and filter the request was sent for, never with
// those on screen when it arrives: a search typed while an older answer was on its way must not
// make the older rows look like the search's.
const fetchGroups = async () => {
  listRequest += 1;
  const current = listRequest;
  const scope = requestedScope();
  isLoading.value = true;
  try {
    const { data } = await WhatsappGroupsAPI.inboxGroups(props.inbox.id, {
      page: scope.page,
      search: scope.search,
      onlyShown: scope.onlyShown,
    });
    if (current !== listRequest) return;
    total.value = data.meta?.total ?? 0;
    shownTotal.value = data.meta?.shown_total ?? 0;
    listTotal.value = scope.onlyShown ? shownTotal.value : total.value;
    // A page past the end (its groups were turned off under "Shown", or the number left them) shows
    // the last one instead.
    const lastPage = Math.max(Math.ceil(listTotal.value / PER_PAGE), 1);
    if (scope.page > lastPage) {
      page.value = lastPage;
      fetchGroups();
      return;
    }
    groups.value = [...data.payload];
    shownScope.value = scope;
    const listed = new Set(groups.value.map(group => group.contact_id));
    selectedIds.value = new Set(
      [...selectedIds.value].filter(id => listed.has(id))
    );
  } catch {
    if (current === listRequest) {
      // The footer goes back to the page still on screen.
      if (shownScope.value) page.value = shownScope.value.page;
      useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.LOAD_ERROR'));
    }
  } finally {
    if (current === listRequest) isLoading.value = false;
  }
};

// A new search, filter or page starts from a clean selection.
const showList = ({ toPage = 1 } = {}) => {
  page.value = toPage;
  clearSelection();
  fetchGroups();
};

const SEARCH_DELAY = 300;
let searchTimer = null;
watch(search, () => {
  clearSelection();
  clearTimeout(searchTimer);
  searchTimer = setTimeout(() => showList(), SEARCH_DELAY);
});
onBeforeUnmount(() => clearTimeout(searchTimer));

const changePage = toPage => {
  if (toPage === page.value) return;
  showList({ toPage });
};

const filterTabs = computed(() => [
  {
    key: 'all',
    label: `${t('INBOX_MGMT.WHATSAPP_GROUPS.FILTER.ALL')} (${total.value})`,
  },
  {
    key: 'shown',
    label: `${t('INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN')} (${shownTotal.value})`,
  },
]);

const setFilter = tab => {
  const shown = tab.key === 'shown';
  if (shown === onlyShown.value) return;
  onlyShown.value = shown;
  showList();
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

// The switch moves at once and the row stays where it is, under "Shown" too: a group turned off
// there leaves the list only when the page, the search or the filter changes. Only that row
// changes, with what the server answered, and the count of the groups on here follows it. A failure
// puts the switch back.
// The count of the groups on here follows a change only while the list it was counted for is shown.
const countShown = (delta, request) => {
  if (request !== listRequest) return;
  shownTotal.value = Math.max(shownTotal.value + delta, 0);
};

const setShown = async (group, shown, message) => {
  const contactId = group.contact_id;
  const previous = !!group.shown;
  const request = listRequest;
  replaceRow({ contact_id: contactId, shown });
  savingIds.value.add(contactId);
  try {
    const { data } = await WhatsappGroupsAPI.setGroupShown(
      props.inbox.id,
      contactId,
      shown
    );
    if (data?.payload?.contact_id === contactId) replaceRow(data.payload);
    if (previous !== shown) countShown(shown ? 1 : -1, request);
    useAlert(message);
  } catch {
    replaceRow({ contact_id: contactId, shown: previous });
    useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.SAVE_ERROR'));
  } finally {
    savingIds.value.delete(contactId);
  }
};

// Reads one group again, for its row only.
const refreshRow = async contactId => {
  try {
    const { data } = await WhatsappGroupsAPI.inboxGroup(
      props.inbox.id,
      contactId
    );
    replaceRow(data.payload);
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
  const request = listRequest;
  const wasShown = !!groups.value.find(
    row => row.contact_id === group.contact_id
  )?.shown;
  disablingAll.value = true;
  try {
    await WhatsappGroupsAPI.disableEverywhere(props.inbox.id, group.contact_id);
    if (wasShown) countShown(-1, request);
    elsewhereRows.value = elsewhereRows.value.map(row => ({
      ...row,
      shown: false,
    }));
    // Off everywhere, this inbox included. The row stays where it is, as one turned off here.
    replaceRow({
      contact_id: group.contact_id,
      shown: false,
      shown_elsewhere_count: 0,
      shown_elsewhere: [],
    });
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
// "Loading" only stands in for a list there is not yet: a new page, search or filter keeps the rows
// on screen until the answer replaces them.
const isFirstLoad = computed(
  () => isLoading.value && groups.value.length === 0
);
const isEmpty = computed(() => !isLoading.value && groups.value.length === 0);
const isSearching = computed(() => !!query().search);

const scopeReady = computed(
  () =>
    !isLoading.value &&
    !!shownScope.value &&
    sameScope(shownScope.value, requestedScope())
);

// Selection, in the way of a mail inbox: the header checkbox selects the page, and once the whole
// page is selected the whole search can be.
const pageIds = computed(() => groups.value.map(group => group.contact_id));
const pageSelected = computed(
  () =>
    pageIds.value.length > 0 &&
    pageIds.value.every(id => selectedIds.value.has(id))
);
const someSelected = computed(
  () => !pageSelected.value && selectedIds.value.size > 0
);
const selectedCount = computed(() =>
  allSelected.value ? listTotal.value : selectedIds.value.size
);
// More groups in the search than on the page: the whole search can be selected.
const canSelectAll = computed(
  () =>
    pageSelected.value &&
    !allSelected.value &&
    listTotal.value > pageIds.value.length
);

const togglePage = checked => {
  allSelected.value = false;
  selectedIds.value = checked ? new Set(pageIds.value) : new Set();
};

// Unchecking one group of a whole search leaves the rest of its page selected, and only them.
const toggleRow = (group, checked) => {
  const ids = allSelected.value
    ? new Set(pageIds.value)
    : new Set(selectedIds.value);
  allSelected.value = false;
  if (checked) ids.add(group.contact_id);
  else ids.delete(group.contact_id);
  selectedIds.value = ids;
};

const isSelected = group =>
  allSelected.value || selectedIds.value.has(group.contact_id);

const selectAll = () => {
  if (!scopeReady.value) return;
  selectedIds.value = new Set(pageIds.value);
  allSelected.value = true;
};

const bulkDialog = ref(null);
// What the confirmation is about: the action, the selection it was counted for and the count.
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

// The rows of the page follow the groups the action changed, where they are. True when it changed
// any since the last read.
const applyBulk = operation => {
  let applied = false;
  (operation.changed_contact_ids || []).forEach(contactId => {
    if (bulkApplied.has(contactId)) return;
    bulkApplied.add(contactId);
    applied = true;
    replaceRow({ contact_id: contactId, shown: operation.shown });
  });
  return applied;
};

// While an action changes groups, the totals on the filters are read again for the list on
// screen, without its rows: the rows follow the action in place, and the page stays as it is until
// the action ends (endBulk). An answer that lands after the list changed is dropped.
const refreshTotals = async () => {
  const current = listRequest;
  const scope = shownScope.value;
  if (!scope) return;
  try {
    const { data } = await WhatsappGroupsAPI.inboxGroups(props.inbox.id, {
      page: scope.page,
      search: scope.search,
      onlyShown: scope.onlyShown,
    });
    if (retired || current !== listRequest) return;
    total.value = data.meta?.total ?? total.value;
    shownTotal.value = data.meta?.shown_total ?? shownTotal.value;
  } catch {
    // The totals are read again when the action ends.
  }
};

const bulkMessage = operation => {
  const count = operation.changed;
  return operation.shown
    ? t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.DONE_ON', { count }, count)
    : t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.DONE_OFF', { count }, count);
};

// When it ends, the page and its totals are read again: the groups it changed may belong to the
// filter now shown, or have left it, and a page read while it ran may hold the old state.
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
    const applied = applyBulk(operation);
    if (operation.status === 'running') {
      if (applied) refreshTotals();
      schedulePoll(pollBulk, operation.stalled ? BULK_POLL * 5 : BULK_POLL);
    } else endBulk(operation);
  } catch {
    schedulePoll(pollBulk, BULK_POLL * 5);
  }
};

// The selection as the server takes it: the ids checked, or the whole search.
const selection = () =>
  allSelected.value
    ? { all: true, ...query() }
    : { all: false, contactIds: [...selectedIds.value] };
const sameSelection = (a, b) => JSON.stringify(a) === JSON.stringify(b);

const toRequest = (shown, scope) =>
  scope.all
    ? { shown, search: scope.search, onlyShown: scope.onlyShown }
    : { shown, contactIds: scope.contactIds };

const askBulk = async shown => {
  if (!scopeReady.value) return;
  const scope = selection();
  bulkCounting.value = true;
  try {
    const { data } = await WhatsappGroupsAPI.bulkSetShown(props.inbox.id, {
      ...toRequest(shown, scope),
      dryRun: true,
    });
    // The selection changed while it was counted: the count is for groups no longer selected.
    if (retired || !sameSelection(scope, selection())) return;
    if (!data.count) {
      useAlert(
        shown
          ? t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.NOTHING_ON')
          : t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.NOTHING_OFF')
      );
      return;
    }
    bulkPending.value = { shown, count: data.count, scope };
    bulkDialog.value?.open();
  } catch {
    if (!retired) useAlert(t('INBOX_MGMT.WHATSAPP_GROUPS.SAVE_ERROR'));
  } finally {
    bulkCounting.value = false;
  }
};

// The operation this browser followed in the inbox, kept until its result is dismissed, so a
// result that came while the page was closed is still shown when it opens again. Browser storage
// can be missing or refuse a write: the tab then only loses that result.
const followedKey = () => `whatsappGroupsBulkFollowed:${props.inbox.id}`;
const followedBulk = () => {
  try {
    return window.localStorage.getItem(followedKey());
  } catch {
    return null;
  }
};
const followBulk = id => {
  try {
    if (id) window.localStorage.setItem(followedKey(), id);
    else window.localStorage.removeItem(followedKey());
  } catch {
    // Only the result after a return is lost.
  }
};

const runBulk = async () => {
  const pending = bulkPending.value;
  if (!pending) return;
  bulkStarting.value = true;
  try {
    const { data } = await WhatsappGroupsAPI.bulkSetShown(
      props.inbox.id,
      toRequest(pending.shown, pending.scope)
    );
    bulkDialog.value?.close();
    if (retired) return;
    clearSelection();
    bulkApplied = new Set();
    bulkOperation.value = data.payload;
    followBulk(data.payload?.id);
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
  followBulk(null);
};

// An operation still running when the page opens is followed again. A finished one is shown only
// when this browser followed it and its result was not dismissed.
const resumeBulk = async () => {
  if (!isAdmin.value) return;
  try {
    const { data } = await WhatsappGroupsAPI.bulkStatus(props.inbox.id);
    const operation = data.payload;
    if (retired || !operation) return;
    if (operation.status === 'running') {
      followBulk(operation.id);
      bulkOperation.value = operation;
      schedulePoll(pollBulk, 0);
    } else if (operation.id === followedBulk()) {
      bulkOperation.value = operation;
    }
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
        <div data-testid="whatsapp-groups-filter">
          <TabBar
            :tabs="filterTabs"
            :initial-active-tab="onlyShown ? 1 : 0"
            @tab-changed="setFilter"
          />
        </div>
      </div>
      <p
        v-if="isSearching && !isFirstLoad"
        class="mb-2 text-xs text-n-slate-11"
        data-testid="whatsapp-groups-found"
      >
        {{
          t('INBOX_MGMT.WHATSAPP_GROUPS.FOUND', { count: listTotal }, listTotal)
        }}
      </p>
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
      <div
        v-if="isAdmin && !isFirstLoad && !isEmpty"
        class="flex flex-wrap items-center gap-3 py-2 border-b border-n-weak"
        data-testid="whatsapp-groups-selection"
      >
        <label
          class="flex items-center"
          data-testid="whatsapp-groups-select-page"
        >
          <Checkbox
            :model-value="pageSelected"
            :indeterminate="someSelected"
            :disabled="!scopeReady"
            @update:model-value="togglePage"
          />
          <span class="sr-only">
            {{ t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.SELECT_PAGE') }}
          </span>
        </label>
        <template v-if="selectedCount > 0">
          <span
            class="text-sm text-n-slate-12"
            data-testid="whatsapp-groups-selected-count"
          >
            {{
              t(
                'INBOX_MGMT.WHATSAPP_GROUPS.BULK.SELECTED',
                { count: selectedCount },
                selectedCount
              )
            }}
          </span>
          <NextButton
            xs
            faded
            slate
            data-testid="whatsapp-groups-bulk-on"
            :label="t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.CONFIRM_ON')"
            :disabled="bulkRunning || bulkCounting || !scopeReady"
            @click="askBulk(true)"
          />
          <NextButton
            xs
            faded
            slate
            data-testid="whatsapp-groups-bulk-off"
            :label="t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.CONFIRM_OFF')"
            :disabled="bulkRunning || bulkCounting || !scopeReady"
            @click="askBulk(false)"
          />
        </template>
      </div>
      <div
        v-if="isAdmin && (canSelectAll || allSelected)"
        class="flex flex-wrap items-center justify-center gap-2 p-2 my-2 text-sm rounded-lg bg-n-alpha-2 text-n-slate-12"
        data-testid="whatsapp-groups-select-notice"
      >
        <template v-if="allSelected">
          <span>
            {{
              t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.ALL_SELECTED', {
                count: listTotal,
              })
            }}
          </span>
          <NextButton
            xs
            link
            data-testid="whatsapp-groups-clear-selection"
            :label="t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.CLEAR')"
            @click="clearSelection"
          />
        </template>
        <template v-else>
          <span>
            {{
              t(
                'INBOX_MGMT.WHATSAPP_GROUPS.BULK.PAGE_SELECTED',
                { count: pageIds.length },
                pageIds.length
              )
            }}
          </span>
          <NextButton
            xs
            link
            data-testid="whatsapp-groups-select-all"
            :disabled="!scopeReady"
            :label="
              t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.SELECT_ALL', {
                count: listTotal,
              })
            "
            @click="selectAll"
          />
        </template>
      </div>
      <ul
        v-if="!isFirstLoad && !isEmpty"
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
          <label
            v-if="isAdmin"
            class="flex items-center"
            data-testid="whatsapp-group-select"
          >
            <Checkbox
              :model-value="isSelected(group)"
              :disabled="!scopeReady"
              @update:model-value="checked => toggleRow(group, checked)"
            />
            <span class="sr-only">
              {{
                t('INBOX_MGMT.WHATSAPP_GROUPS.BULK.SELECT_ROW', {
                  groupName: group.name,
                })
              }}
            </span>
          </label>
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
      <PaginationFooter
        v-if="listTotal > 0 && !isFirstLoad"
        class="mt-3"
        :current-page="page"
        :total-items="listTotal"
        :items-per-page="PER_PAGE"
        data-testid="whatsapp-groups-pagination"
        @update:current-page="changePage"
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
    />
  </div>
</template>
