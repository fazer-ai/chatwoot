<script setup>
import { computed } from 'vue';
import { useStore } from 'vuex';
import { useMapGetter } from 'dashboard/composables/store';
import { useAlert, useAssignmentError } from 'dashboard/composables';
import { useI18n } from 'vue-i18n';
import { isAIOwnedPending } from 'dashboard/helper/groupConsolidation';

import Banner from 'dashboard/components/ui/Banner.vue';

const props = defineProps({
  message: {
    type: String,
    default: '',
  },
  isOnPrivateNote: {
    type: Boolean,
    default: false,
  },
  // The replica picked under "Send as" in a WhatsApp group's consolidated view, with the state the
  // replicas panel loaded for it: the bot that holds it is the one to take over (#1158).
  sendingReplica: {
    type: Object,
    default: null,
  },
});

const store = useStore();
const { t } = useI18n();

const currentChat = useMapGetter('getSelectedChat');
const currentUser = useMapGetter('getCurrentUser');

// The human holding the conversation the reply goes to: the replica picked under "Send as", if any.
const assignedAgent = computed(() =>
  props.sendingReplica
    ? props.sendingReplica.assignee
    : currentChat.value?.meta?.assignee
);
// Where the assignment prompts act: the replica picked under "Send as", the opened chat otherwise.
const replyConversationId = computed(
  () => props.sendingReplica?.id ?? currentChat.value?.id
);

// The store action owns the optimistic write and its rollback, and a rejected
// claim (an inbox with `prevent_assignment_takeover` answers 409) rolls back.
const selfAssignConversation = async conversationId => {
  const { avatar_url, ...rest } = currentUser.value || {};
  await store.dispatch('assignAgent', {
    conversationId,
    assignee: { ...rest, thumbnail: avatar_url },
    assigneeType: 'User',
  });
};

const showSelfAssignBanner = computed(
  () =>
    props.message !== '' &&
    !props.isOnPrivateNote &&
    (!assignedAgent.value || assignedAgent.value.id !== currentUser.value?.id)
);

const showBotHandoffBanner = computed(() =>
  isAIOwnedPending(props.sendingReplica, currentChat.value)
);

// The panel's state names a replica's human assignee only, so a picked replica's bot goes by the
// fallback name.
const botAssigneeName = computed(
  () =>
    (!props.sendingReplica && assignedAgent.value?.name) ||
    t('CONVERSATION.BOT_HANDOFF_FALLBACK_ASSIGNEE')
);

// A replica picked under "Send as" is read again with its siblings after it changes hands, since the
// banners and the lock read the panel's state of it. A failed reload leaves them as they were until the
// panel loads again. The assignment itself went through.
const refreshPickedReplica = () => {
  if (props.sendingReplica) {
    store.dispatch('fetchGroupReplicas', currentChat.value.id).catch(() => {});
  }
};

const onClickSelfAssign = async () => {
  try {
    await selfAssignConversation(replyConversationId.value);
    useAlert(t('CONVERSATION.CHANGE_AGENT'));
    refreshPickedReplica();
  } catch (error) {
    useAssignmentError(error, t('CONVERSATION.CHANGE_AGENT_FAILED'));
  }
};

// Takes over the conversation the reply goes to.
const onClickBotHandoff = async () => {
  const conversationId = replyConversationId.value;
  try {
    await selfAssignConversation(conversationId);
    store.commit('CHANGE_CONVERSATION_STATUS', {
      conversationId,
      status: 'open',
      snoozedUntil: null,
    });
    useAlert(t('CONVERSATION.BOT_HANDOFF_SUCCESS'));
    refreshPickedReplica();
  } catch (error) {
    useAssignmentError(error, t('CONVERSATION.BOT_HANDOFF_ERROR'));
  }
};
</script>

<template>
  <Banner
    v-if="showSelfAssignBanner && !showBotHandoffBanner"
    action-button-variant="ghost"
    color-scheme="secondary"
    class="mx-2 mb-2 rounded-lg !py-2"
    :banner-message="$t('CONVERSATION.NOT_ASSIGNED_TO_YOU')"
    has-action-button
    :action-button-label="$t('CONVERSATION.ASSIGN_TO_ME')"
    @primary-action="onClickSelfAssign"
  />
  <Banner
    v-if="showBotHandoffBanner"
    action-button-variant="ghost"
    color-scheme="secondary"
    class="mx-2 mb-2 rounded-lg !py-2"
    :banner-message="
      $t('CONVERSATION.BOT_HANDOFF_MESSAGE', {
        assigneeName: botAssigneeName,
      })
    "
    has-action-button
    :action-button-label="$t('CONVERSATION.BOT_HANDOFF_ACTION')"
    @primary-action="onClickBotHandoff"
  />
</template>
