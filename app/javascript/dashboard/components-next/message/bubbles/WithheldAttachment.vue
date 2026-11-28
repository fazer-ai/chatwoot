<script setup>
import BaseBubble from './Base.vue';

// The file was taken out of the conversation on purpose. The bubble says so in neutral words and
// shows nothing that came from the file: no preview, no link, no name. A message with a caption never
// gets here: the text bubble keeps the caption, and the chips carry this same note.
</script>

<template>
  <BaseBubble class="px-4 py-3 text-sm" data-bubble-name="withheld-attachment">
    <p class="m-0 text-n-slate-11">
      {{ $t('CONVERSATION.ATTACHMENT_WITHHELD') }}
    </p>
  </BaseBubble>
</template>
