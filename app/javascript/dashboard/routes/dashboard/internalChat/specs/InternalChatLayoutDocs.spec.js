import { describe, it, expect, vi } from 'vitest';
import { defineComponent, ref } from 'vue';
import { mount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import InternalChatLayout from '../InternalChatLayout.vue';

// With no channel open, the internal chat's empty state links the internal chat guide on
// docs.fazer.ai.

let routeParams = {};
vi.mock('vue-router', () => ({
  useRoute: () => ({ params: routeParams, name: 'internal_chat' }),
}));
vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({
    getters: { 'internalChat/getChannelById': () => null },
    dispatch: () => Promise.resolve(),
  }),
}));
vi.mock('dashboard/composables', () => ({ useAlert: vi.fn() }));
vi.mock('dashboard/composables/useInternalChatSidebar', () => ({
  useInternalChatSidebar: () => ({ isCollapsed: ref(false), expand: vi.fn() }),
}));

const FazerAiDocsLinkStub = defineComponent({
  name: 'FazerAiDocsLink',
  // eslint-disable-next-line vue/no-unused-properties
  props: { path: { type: String, required: true } },
  template: '<a class="FazerAiDocsLink-stub"><slot /></a>',
});

const mountLayout = () =>
  mount(InternalChatLayout, {
    global: {
      plugins: [createI18n({ legacy: false, locale: 'en', messages: {} })],
      stubs: {
        ChannelSidebar: true,
        ChannelView: true,
        Icon: true,
        RouterView: true,
        FazerAiDocsLink: FazerAiDocsLinkStub,
      },
    },
  });

describe('InternalChatLayout docs link', () => {
  it('links the internal chat guide from the empty state', () => {
    routeParams = {};
    const link = mountLayout().findComponent(FazerAiDocsLinkStub);
    expect(link.props('path')).toBe('/docs/chatwoot/guides/internal-chat');
    expect(link.text()).toBe('FAZER_AI_DOCS.INTERNAL_CHAT');
  });
});
