import { useAlert } from 'dashboard/composables';
import { TRANSLATION_PROVIDERS } from 'dashboard/helper/translationProvider';
import { parseAPIErrorResponse } from 'dashboard/store/utils/api';
import ConversationApi from '../../../../api/inbox/conversation';
import MessageApi from '../../../../api/inbox/message';
import types from '../../../mutation-types';
import { isTranslatable } from '../helpers';

let integrationsRequest = null;

// Google Translate counts as available only once the integrations are loaded, and the dashboard
// loads them lazily, so the first auto translate run waits for them.
const loadIntegrations = (dispatch, rootGetters) => {
  if (rootGetters['integrations/getAppIntegrations'].length) return null;

  integrationsRequest ??= dispatch('integrations/get', null, {
    root: true,
  }).finally(() => {
    integrationsRequest = null;
  });
  return integrationsRequest;
};

// Each translation arrives later through the message updated event, which ends the pending state.
// Resolves to the alert a failure deserves, if any.
const requestTranslations = async (commit, conversationId, payload) => {
  commit(types.SET_AUTO_TRANSLATING, { ...payload, translating: true });
  try {
    await MessageApi.autoTranslate(conversationId, payload.messageIds);
    return null;
  } catch (error) {
    // Left retryable for the next change; a 403 only means the feature was switched off since this tab loaded.
    commit(types.SET_AUTO_TRANSLATING, { ...payload, translating: undefined });
    return error.response?.status === 403 ? null : parseAPIErrorResponse(error);
  }
};

export default {
  async translateMessage(_, { conversationId, messageId, targetLanguage }) {
    await MessageApi.translateMessage(
      conversationId,
      messageId,
      targetLanguage
    );
  },

  async setConversationAutoTranslate(_, { conversationId, disabled }) {
    await ConversationApi.update(conversationId, {
      auto_translate_disabled: disabled,
    });
  },

  async autoTranslateMessages(
    { state, commit, dispatch, getters, rootGetters },
    conversationId
  ) {
    if (getters.getAutoTranslate.provider === TRANSLATION_PROVIDERS.GOOGLE) {
      await loadIntegrations(dispatch, rootGetters);
    }

    const { enabled, locale, disabledInConversation } =
      getters.getAutoTranslate;
    const chat = getters.getSelectedChat;
    if (
      !enabled ||
      disabledInConversation ||
      (conversationId !== state.selectedChatId &&
        !chat.consolidatedReplicaIds?.includes(conversationId))
    ) {
      return;
    }

    const attempted = state.autoTranslating[locale] ?? {};
    // A WhatsApp group's consolidated timeline holds rows of several conversations, and the server
    // takes only messages of the one asked: one request each, so one failing leaves the others.
    const idsByConversation = new Map();
    (chat.messages ?? [])
      .filter(
        message =>
          isTranslatable(message) &&
          !message.content_attributes?.translations?.[locale] &&
          attempted[message.id] === undefined
      )
      .forEach(message => {
        const id = message.conversation_id ?? state.selectedChatId;
        idsByConversation.set(id, [
          ...(idsByConversation.get(id) ?? []),
          message.id,
        ]);
      });

    const alerts = await Promise.all(
      [...idsByConversation].map(([id, messageIds]) =>
        requestTranslations(commit, id, { locale, messageIds })
      )
    );
    new Set(alerts.filter(Boolean)).forEach(alert => useAlert(alert));
  },
};
