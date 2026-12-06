<script setup>
import { computed } from 'vue';
import NextButton from 'dashboard/components-next/button/Button.vue';
import NextInput from 'dashboard/components-next/input/Input.vue';
import TextArea from 'dashboard/components-next/textarea/TextArea.vue';
import { INTERACTIVE_LIST_LIMITS } from 'dashboard/routes/dashboard/settings/automation/constants.js';
import { countCharacters } from 'dashboard/helper/validations';

const props = defineProps({
  modelValue: {
    type: [Object, Array],
    default: () => ({}),
  },
});

const emit = defineEmits(['update:modelValue']);

const params = computed(() => {
  const value = Array.isArray(props.modelValue)
    ? props.modelValue[0]
    : props.modelValue;
  return typeof value === 'object' && value !== null ? value : {};
});

const items = computed(() =>
  Array.isArray(params.value.items) && params.value.items.length
    ? params.value.items
    : [{ title: '', description: '' }]
);

const canAddItem = computed(
  () => items.value.length < INTERACTIVE_LIST_LIMITS.MAX_ITEMS
);

const updateParams = updates => {
  emit('update:modelValue', [
    { ...params.value, items: items.value, ...updates },
  ]);
};

const body = computed({
  get: () => params.value.body || '',
  set: value => updateParams({ body: value }),
});

const buttonText = computed({
  get: () => params.value.button_text || '',
  set: value => updateParams({ button_text: value }),
});

const updateItem = (index, field, value) => {
  const newItems = items.value.map((item, i) =>
    i === index ? { ...item, [field]: value } : item
  );
  updateParams({ items: newItems });
};

const addItem = () => {
  if (!canAddItem.value) return;
  updateParams({ items: [...items.value, { title: '', description: '' }] });
};

// The limits are shown as counters instead of a native `maxlength`, which counts an emoji as two
// characters and would stop a title the backend accepts.
const counter = (value, limit) => ({
  message: `${countCharacters(value)} / ${limit}`,
  messageType: countCharacters(value) > limit ? 'error' : 'info',
});

const removeItem = index => {
  updateParams({ items: items.value.filter((_, i) => i !== index) });
};
</script>

<template>
  <div class="flex flex-col gap-3">
    <TextArea
      v-model="body"
      :label="$t('AUTOMATION.ACTION.INTERACTIVE_LIST.BODY_LABEL')"
      :placeholder="$t('AUTOMATION.ACTION.INTERACTIVE_LIST.BODY_PLACEHOLDER')"
      v-bind="counter(body, INTERACTIVE_LIST_LIMITS.MAX_BODY_LENGTH)"
      auto-height
      data-testid="interactive-list-body"
    />
    <NextInput
      v-model="buttonText"
      size="sm"
      :label="$t('AUTOMATION.ACTION.INTERACTIVE_LIST.BUTTON_LABEL')"
      :placeholder="$t('AUTOMATION.ACTION.INTERACTIVE_LIST.BUTTON_PLACEHOLDER')"
      v-bind="
        counter(buttonText, INTERACTIVE_LIST_LIMITS.MAX_BUTTON_TEXT_LENGTH)
      "
      data-testid="interactive-list-button"
    />
    <div class="flex flex-col gap-2">
      <span class="text-heading-3 text-n-slate-12">
        {{ $t('AUTOMATION.ACTION.INTERACTIVE_LIST.ITEMS_LABEL') }}
      </span>
      <div
        v-for="(item, index) in items"
        :key="index"
        class="flex items-start gap-2"
        data-testid="interactive-list-item"
      >
        <NextInput
          :model-value="item.title"
          size="sm"
          class="flex-1"
          :placeholder="
            $t('AUTOMATION.ACTION.INTERACTIVE_LIST.ITEM_TITLE_PLACEHOLDER')
          "
          v-bind="
            counter(
              item.title?.trim(),
              INTERACTIVE_LIST_LIMITS.MAX_TITLE_LENGTH
            )
          "
          data-testid="interactive-list-item-title"
          @update:model-value="value => updateItem(index, 'title', value)"
        />
        <NextInput
          :model-value="item.description"
          size="sm"
          class="flex-[2]"
          :placeholder="
            $t(
              'AUTOMATION.ACTION.INTERACTIVE_LIST.ITEM_DESCRIPTION_PLACEHOLDER'
            )
          "
          v-bind="
            counter(
              item.description,
              INTERACTIVE_LIST_LIMITS.MAX_DESCRIPTION_LENGTH
            )
          "
          data-testid="interactive-list-item-description"
          @update:model-value="value => updateItem(index, 'description', value)"
        />
        <NextButton
          sm
          faded
          slate
          icon="i-lucide-x"
          class="flex-shrink-0"
          :disabled="items.length === 1"
          :aria-label="
            $t('AUTOMATION.ACTION.INTERACTIVE_LIST.REMOVE_ITEM', {
              position: index + 1,
            })
          "
          data-testid="interactive-list-item-remove"
          @click="removeItem(index)"
        />
      </div>
      <div>
        <NextButton
          sm
          faded
          blue
          icon="i-lucide-plus"
          :disabled="!canAddItem"
          :label="$t('AUTOMATION.ACTION.INTERACTIVE_LIST.ADD_ITEM')"
          data-testid="interactive-list-add-item"
          @click="addItem"
        />
      </div>
    </div>
    <p class="mb-0 text-label-small text-n-slate-11">
      {{ $t('AUTOMATION.ACTION.INTERACTIVE_LIST.HELP') }}
    </p>
  </div>
</template>
