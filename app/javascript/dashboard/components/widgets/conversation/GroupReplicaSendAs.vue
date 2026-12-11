<script setup>
import { computed, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import Select from 'dashboard/components-next/select/Select.vue';

// Which of a WhatsApp group's replicas a reply is written in, in the group's consolidated view
// (#1131): the inbox whose number it leaves through. Only replicas whose number is still in the
// group are offered. The pick starts at the replica the view was opened from, or at the most recently
// active one when that one can no longer answer.
const props = defineProps({
  chatId: { type: Number, required: true },
  replicas: { type: Array, default: () => [] },
});

const modelValue = defineModel({ type: Number, default: null });
const { t } = useI18n();

const answerable = computed(() =>
  props.replicas.filter(replica => replica.reply_open)
);

const options = computed(() =>
  answerable.value.map(replica => ({
    value: String(replica.id),
    label: replica.inbox_name,
  }))
);

const defaultId = () => {
  const own = answerable.value.find(replica => replica.id === props.chatId);
  if (own) return own.id;
  const [latest] = [...answerable.value].sort(
    (a, b) => (b.last_activity_at || 0) - (a.last_activity_at || 0)
  );
  return latest?.id ?? null;
};

watch(
  answerable,
  now => {
    if (!now.some(replica => replica.id === modelValue.value)) {
      modelValue.value = defaultId();
    }
  },
  { immediate: true }
);

const selected = computed({
  get: () => (modelValue.value == null ? '' : String(modelValue.value)),
  set: value => {
    modelValue.value = value ? Number(value) : null;
  },
});
</script>

<!-- eslint-disable-next-line vue/no-root-v-if -->
<template>
  <div
    v-if="options.length"
    class="flex items-center gap-2 px-4 pt-2"
    data-testid="group-replica-send-as"
  >
    <span class="text-xs text-n-slate-11">
      {{ t('CONVERSATION.GROUP_SEND_AS.LABEL') }}
    </span>
    <Select
      v-model="selected"
      :options="options"
      :aria-label="t('CONVERSATION.GROUP_SEND_AS.LABEL')"
    />
  </div>
</template>
