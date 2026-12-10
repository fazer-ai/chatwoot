<script setup>
import { ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useAccount } from 'dashboard/composables/useAccount';
import { useAlert } from 'dashboard/composables';
import SectionLayout from './SectionLayout.vue';
import Switch from 'next/switch/Switch.vue';

// WhatsApp groups filed in one conversation per inbox (Whatsapp::Groups::Replicas).
const { t } = useI18n();
const isEnabled = ref(false);

const { currentAccount, updateAccount } = useAccount();

watch(
  currentAccount,
  () => {
    isEnabled.value =
      currentAccount.value?.settings?.whatsapp_group_replicas === true;
  },
  { deep: true, immediate: true }
);

const toggle = async () => {
  try {
    await updateAccount({ whatsapp_group_replicas: isEnabled.value });
    useAlert(t('GENERAL_SETTINGS.FORM.WHATSAPP_GROUP_REPLICAS.API.SUCCESS'));
  } catch (error) {
    isEnabled.value =
      currentAccount.value?.settings?.whatsapp_group_replicas === true;
    useAlert(t('GENERAL_SETTINGS.FORM.WHATSAPP_GROUP_REPLICAS.API.ERROR'));
  }
};
</script>

<template>
  <SectionLayout
    :title="t('GENERAL_SETTINGS.FORM.WHATSAPP_GROUP_REPLICAS.TITLE')"
    :description="t('GENERAL_SETTINGS.FORM.WHATSAPP_GROUP_REPLICAS.NOTE')"
    with-border
  >
    <template #headerActions>
      <div class="flex justify-end">
        <Switch
          v-model="isEnabled"
          data-test-id="whatsapp-group-replicas-switch"
          @change="toggle"
        />
      </div>
    </template>
  </SectionLayout>
</template>
