<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import { useMapGetter } from 'dashboard/composables/store';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import { fazerAiDocsUrl } from 'shared/helpers/fazerAiDocs';

// A short text link to the docs.fazer.ai guide for the task on screen, in the interface's language
// and in a new tab. It never competes with the screen's own action, and a custom-branded
// installation does not show it, like the other links to the product's own site.
const props = defineProps({
  path: { type: String, required: true },
});

const { locale } = useI18n();
const isACustomBrandedInstance = useMapGetter(
  'globalConfig/isACustomBrandedInstance'
);

const href = computed(() => fazerAiDocsUrl(props.path, locale.value));
</script>

<!-- eslint-disable-next-line vue/no-root-v-if -->
<template>
  <a
    v-if="!isACustomBrandedInstance"
    :href="href"
    target="_blank"
    rel="noopener noreferrer"
    class="inline-flex items-center gap-1.5 text-sm text-n-brand hover:underline"
  >
    <Icon icon="i-lucide-book-open" class="size-3.5 flex-shrink-0" />
    <slot />
  </a>
</template>
