<script setup>
import { computed } from 'vue';
import BaseBubble from './Base.vue';
import { useI18n } from 'vue-i18n';
import { CONTENT_TYPES } from '../constants.js';
import { useMessageContext } from '../provider.js';
import { useInbox } from 'dashboard/composables/useInbox';

const { content, contentAttributes, contentType } = useMessageContext();
const { t } = useI18n();
const { isAWebWidgetInbox } = useInbox();

const formValues = computed(() => {
  if (contentType.value === CONTENT_TYPES.FORM) {
    const { items, submittedValues = [] } = contentAttributes.value;

    if (submittedValues.length) {
      return submittedValues.map(submittedValue => {
        const item = items.find(
          formItem => formItem.name === submittedValue.name
        );
        return {
          title: submittedValue.value,
          value: submittedValue.value,
          label: item?.label,
        };
      });
    }

    return [];
  }

  if (contentType.value === CONTENT_TYPES.INPUT_SELECT) {
    const [item] = contentAttributes.value?.submittedValues ?? [];
    if (!item) return [];

    return [
      {
        title: item.title,
        value: item.value,
        label: '',
      },
    ];
  }

  return [];
});

// A list sent by the interactive list automation names its button. Its options are shown always, so the
// history keeps what the contact was offered: the choice itself arrives as a separate incoming message.
const offeredList = computed(() => {
  if (contentType.value !== CONTENT_TYPES.INPUT_SELECT) return null;

  const { buttonText, items } = contentAttributes.value ?? {};
  if (!buttonText || !Array.isArray(items)) return null;

  return { buttonText, items };
});
</script>

<template>
  <BaseBubble class="px-4 py-3" data-bubble-name="csat">
    <span v-dompurify-html="content" :title="content" />
    <div
      v-if="offeredList"
      class="flex flex-col gap-2 mt-3"
      data-testid="offered-list"
    >
      <span
        class="inline-flex items-center gap-1.5 font-medium"
        data-testid="offered-list-button"
      >
        <span class="i-lucide-list size-4" />
        {{ offeredList.buttonText }}
      </span>
      <ol class="flex flex-col gap-1 m-0 ps-5 list-decimal">
        <li
          v-for="item in offeredList.items"
          :key="item.value || item.title"
          data-testid="offered-list-item"
        >
          <span>{{ item.title }}</span>
          <span
            v-if="item.description"
            class="block text-label-small text-n-slate-11"
          >
            {{ item.description }}
          </span>
        </li>
      </ol>
    </div>
    <dl v-if="formValues.length" class="mt-4">
      <template v-for="item in formValues" :key="item.title">
        <dt class="text-n-slate-11 italic mt-2">
          {{ item.label || t('CONVERSATION.RESPONSE') }}
        </dt>
        <dd>{{ item.title }}</dd>
      </template>
    </dl>
    <div v-else-if="isAWebWidgetInbox" class="my-2 font-medium">
      {{ t('CONVERSATION.NO_RESPONSE') }}
    </div>
  </BaseBubble>
</template>
