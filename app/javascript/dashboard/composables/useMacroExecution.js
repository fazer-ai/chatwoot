import { ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { useAlert, useTrack } from 'dashboard/composables';
import { useStore, useMapGetter } from 'dashboard/composables/store';
import { useConversationRequiredAttributes } from 'dashboard/composables/useConversationRequiredAttributes';
import { CONVERSATION_EVENTS } from 'dashboard/helper/AnalyticsHelper/events';
import { actionConversationId } from 'dashboard/store/modules/conversations/groupConsolidation';

// change_status is not offered by the macro builder, but the API accepts it and
// it resolves the conversation just like resolve_conversation does. Its param is
// stored as raw JSON, so the status can be the enum name or its integer value.
const RESOLVED_STATUSES = ['resolved', 1];

export const resolvesConversation = macro =>
  macro.actions.some(
    ({ action_name: name, action_params: params }) =>
      name === 'resolve_conversation' ||
      (name === 'change_status' && RESOLVED_STATUSES.includes(params?.[0]))
  );

/**
 * Runs a macro against a conversation, holding back the ones that resolve it until
 * the required custom attributes are filled in.
 *
 * `execute` returns the attributes to prompt for when the caller has to open the
 * modal first, and null once the macro has been handed off.
 */
export function useMacroExecution() {
  const store = useStore();
  const { t } = useI18n();
  const { checkMissingAttributes } = useConversationRequiredAttributes();

  const conversationById = useMapGetter('getConversationById');

  const executingMacroId = ref(null);
  const pendingExecution = ref(null);

  const customAttributesFor = conversationId =>
    conversationById.value(conversationId)?.custom_attributes || {};

  const runMacro = async (
    { macro, conversationId },
    skippedResolve = false
  ) => {
    try {
      executingMacroId.value = macro.id;
      await store.dispatch('macros/execute', {
        macroId: macro.id,
        conversationIds: [conversationId],
      });
      useTrack(CONVERSATION_EVENTS.EXECUTED_A_MACRO);
      useAlert(
        skippedResolve
          ? t('MACROS.EXECUTE.EXECUTED_WITHOUT_RESOLVING')
          : t('MACROS.EXECUTE.EXECUTED_SUCCESSFULLY')
      );
    } catch (error) {
      useAlert(t('MACROS.ERROR'));
    } finally {
      executingMacroId.value = null;
    }
  };

  const execute = (macro, conversationId) => {
    const execution = { macro, conversationId };

    if (!resolvesConversation(macro)) {
      runMacro(execution);
      return null;
    }

    const customAttributes = customAttributesFor(conversationId);
    const { hasMissing, missing } = checkMissingAttributes(customAttributes);
    if (!hasMissing) {
      runMacro(execution);
      return null;
    }

    pendingExecution.value = execution;
    return { missing, customAttributes };
  };

  const submitPendingAttributes = async ({ attributes }) => {
    const execution = pendingExecution.value;
    pendingExecution.value = null;

    try {
      // Only the fields filled in are sent, merged on the server into what the conversation has
      // saved: the conversation may have left the list while the prompt was open (a sibling replica
      // dropped on a list refresh), and its attributes read here would then come back empty.
      await store.dispatch('updateCustomAttributes', {
        conversationId: execution.conversationId,
        customAttributes: attributes,
        merge: true,
      });
    } catch (error) {
      useAlert(t('CUSTOM_ATTRIBUTES.FORM.UPDATE.ERROR'));
      return;
    }

    runMacro(execution);
  };

  // Dismissing the modal still runs the macro, the backend leaves the
  // conversation unresolved while the required attributes are empty.
  const dismissPendingAttributes = () => {
    if (!pendingExecution.value) return;

    runMacro(pendingExecution.value, true);
    pendingExecution.value = null;
  };

  // Runs `macro` on `conversationId`, loading it first when it is not in the list, which happens to
  // a sibling replica picked under "Send as" (the list holds the group's representative). Without it
  // its saved attributes are unknown, and the required-attributes prompt would start empty and
  // replace them all on save, so the macro does not run and the agent is told.
  const executeOn = async (macro, conversationId) => {
    if (!conversationById.value(conversationId)) {
      await store.dispatch('getConversation', conversationId);
    }
    if (!conversationById.value(conversationId)) {
      useAlert(t('CONVERSATION.GROUP_REPLICAS.MACRO_TARGET_UNAVAILABLE'));
      return null;
    }
    return execute(macro, conversationId);
  };

  // Runs `macro` from the conversation open as `chat`: on the replica picked under "Send as" when
  // it is a WhatsApp group's consolidated view, so every entry point acts on the same conversation
  // the composer sends to.
  const executeOnChat = (macro, chat) =>
    executeOn(macro, actionConversationId(store.state.conversations, chat));

  return {
    executingMacroId,
    execute,
    executeOn,
    executeOnChat,
    submitPendingAttributes,
    dismissPendingAttributes,
  };
}
