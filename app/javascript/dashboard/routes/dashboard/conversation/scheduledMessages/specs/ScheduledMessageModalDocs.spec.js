import { describe, it, expect, vi } from 'vitest';
import { defineComponent } from 'vue';
import { shallowMount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import ScheduledMessageModal from '../ScheduledMessageModal.vue';

// The window that schedules a message links the scheduled messages guide on docs.fazer.ai.

vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({
    getters: { 'inboxes/getWhatsAppTemplates': () => [] },
    dispatch: () => Promise.resolve(),
  }),
  useMapGetter: getter => ({
    value: getter === 'inboxes/getInbox' ? () => ({}) : {},
  }),
}));
vi.mock('dashboard/composables', () => ({ useAlert: vi.fn() }));

const FazerAiDocsLinkStub = defineComponent({
  name: 'FazerAiDocsLink',
  // eslint-disable-next-line vue/no-unused-properties
  props: { path: { type: String, required: true } },
  template: '<a class="FazerAiDocsLink-stub"><slot /></a>',
});

const WootModalStub = defineComponent({
  name: 'WootModal',
  template: '<div><slot /></div>',
});

describe('ScheduledMessageModal docs link', () => {
  it('links the scheduled messages guide', () => {
    const wrapper = shallowMount(ScheduledMessageModal, {
      props: { show: true, conversationId: 1, inboxId: 1 },
      global: {
        plugins: [createI18n({ legacy: false, locale: 'en', messages: {} })],
        stubs: {
          WootModal: WootModalStub,
          FazerAiDocsLink: FazerAiDocsLinkStub,
        },
      },
    });
    const link = wrapper.findComponent(FazerAiDocsLinkStub);
    expect(link.props('path')).toBe('/docs/chatwoot/guides/scheduled-messages');
    expect(link.text()).toBe('FAZER_AI_DOCS.SCHEDULED_MESSAGES');
  });
});
