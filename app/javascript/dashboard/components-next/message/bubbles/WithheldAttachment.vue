<script setup>
import BaseBubble from './Base.vue';
import FormattedContent from './Text/FormattedContent.vue';
import { useMessageContext } from '../provider.js';

// The file was taken out of the conversation on purpose. The bubble says so in neutral words and
// shows nothing that came from the file: no preview, no link, no name.
const { content } = useMessageContext();
</script>

<template>
  <BaseBubble class="px-4 py-3 text-sm" data-bubble-name="withheld-attachment">
    <FormattedContent v-if="content" :content="content" class="mb-2" />
    <p class="m-0 text-n-slate-11">
      {{ $t('CONVERSATION.ATTACHMENT_WITHHELD') }}
    </p>
  </BaseBubble>
</template>
