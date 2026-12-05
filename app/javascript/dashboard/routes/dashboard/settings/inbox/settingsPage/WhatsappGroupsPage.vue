<script setup>
import { computed, onMounted, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { useStore } from 'vuex';
import { useAlert } from 'dashboard/composables';
import { useAdmin } from 'dashboard/composables/useAdmin';
import { dynamicTime } from 'shared/helpers/timeHelper';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';
import Avatar from 'next/avatar/Avatar.vue';
import NextButton from 'dashboard/components-next/button/Button.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';

// The WhatsApp groups this inbox's number is in, and whether each one is shown here. A group
// is hidden until it is shown in an inbox; then it is one conversation there, fed by every
// number that is in it (Whatsapp::Groups::Admission on the server). A group shown in another
// inbox can be brought here, which closes the conversation there and opens one here.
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

const bringHere = group =>
  setShown(group, true, t('INBOX_MGMT.WHATSAPP_GROUPS.BROUGHT_HERE'));

// What a row offers: nothing for a group the number left, only turning it off for a blocked
// group this inbox is set to show (unblocking would bring it back here), the move for a group
// shown in another inbox, and the switch otherwise.
const stateOf = group => {
  if (group.left) return 'left';
  if (group.blocked) return 'blocked';
  if (group.shown_elsewhere) return 'elsewhere';
  return 'here';
};

// An inbox the viewer cannot see is only said to exist, not named.
const elsewhereLabel = group =>
  group.owner_inbox
    ? t('INBOX_MGMT.WHATSAPP_GROUPS.SHOWN_IN', {
        inboxName: group.owner_inbox.name,
      })
    : t('INBOX_MGMT.WHATSAPP_GROUPS.SHOWN_ELSEWHERE');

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
  <!-- Title and explanation above the list at full width, not in the narrow side column of
  SettingsSection: the explanation is one line, and that column would wrap it into four. -->
  <div class="mx-6 max-w-4xl py-8">
    <header class="mb-6">
      <p class="text-base text-n-brand mb-0 font-medium">
        {{ t('INBOX_MGMT.WHATSAPP_GROUPS.TITLE') }}
      </p>
      <p
        class="text-sm mt-2 mb-0 text-n-slate-11 leading-5 tracking-normal"
        data-testid="whatsapp-groups-description"
      >
        {{ t('INBOX_MGMT.WHATSAPP_GROUPS.DESCRIPTION') }}
      </p>
    </header>
    <section>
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
          <span
            v-if="stateOf(group) === 'left'"
            class="text-xs text-n-slate-11"
            data-testid="whatsapp-group-left"
          >
            {{ t('INBOX_MGMT.WHATSAPP_GROUPS.LEFT') }}
          </span>
          <div
            v-else-if="stateOf(group) === 'blocked'"
            class="flex items-center gap-3"
          >
            <span
              class="text-xs text-n-slate-11"
              data-testid="whatsapp-group-blocked"
            >
              {{ t('INBOX_MGMT.WHATSAPP_GROUPS.BLOCKED') }}
            </span>
            <label
              v-if="group.owner_here"
              class="flex items-center gap-2 text-xs text-n-slate-11"
              data-testid="whatsapp-group-shown"
            >
              {{ t('INBOX_MGMT.WHATSAPP_GROUPS.SHOW_LABEL') }}
              <Switch
                model-value
                :disabled="!isAdmin || savingId === group.contact_id"
                :aria-label="
                  t('INBOX_MGMT.WHATSAPP_GROUPS.SHOW_ARIA', {
                    groupName: group.name,
                  })
                "
                @update:model-value="toggleShown(group, false)"
              />
            </label>
          </div>
          <div
            v-else-if="stateOf(group) === 'elsewhere'"
            class="flex items-center gap-3"
          >
            <span
              class="text-xs text-n-slate-11"
              data-testid="whatsapp-group-elsewhere"
            >
              {{ elsewhereLabel(group) }}
            </span>
            <NextButton
              v-if="isAdmin"
              xs
              faded
              slate
              :label="t('INBOX_MGMT.WHATSAPP_GROUPS.BRING_HERE')"
              :is-loading="savingId === group.contact_id"
              :disabled="savingId === group.contact_id"
              data-testid="whatsapp-group-bring-here"
              @click="bringHere(group)"
            />
          </div>
          <label
            v-else
            class="flex items-center gap-2 text-xs text-n-slate-11"
            data-testid="whatsapp-group-shown"
          >
            {{ t('INBOX_MGMT.WHATSAPP_GROUPS.SHOW_LABEL') }}
            <Switch
              :model-value="!!group.shown_here"
              :disabled="!isAdmin || savingId === group.contact_id"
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
    </section>
  </div>
</template>
