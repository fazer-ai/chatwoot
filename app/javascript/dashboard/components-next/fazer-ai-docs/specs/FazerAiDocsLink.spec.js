import { describe, it, expect, vi, beforeEach } from 'vitest';
import { mount } from '@vue/test-utils';
import { ref } from 'vue';
import { createI18n } from 'vue-i18n';
import FazerAiDocsLink from '../FazerAiDocsLink.vue';

const customBranded = ref(false);
vi.mock('dashboard/composables/store', () => ({
  useMapGetter: () => customBranded,
}));

const mountLink = locale =>
  mount(FazerAiDocsLink, {
    props: { path: '/docs/chatwoot/guides/scheduled-messages' },
    slots: { default: 'Guide' },
    global: {
      plugins: [createI18n({ legacy: false, locale, messages: {} })],
    },
  });

describe('FazerAiDocsLink', () => {
  beforeEach(() => {
    customBranded.value = false;
  });

  it('opens the guide in the interface language, in a new tab', () => {
    const link = mountLink('pt_BR').find('a');
    expect(link.attributes('href')).toBe(
      'https://docs.fazer.ai/docs/chatwoot/guides/scheduled-messages'
    );
    expect(link.attributes('target')).toBe('_blank');
    expect(link.attributes('rel')).toBe('noopener noreferrer');
    expect(link.text()).toBe('Guide');
  });

  it('opens the English guide for English', () => {
    expect(mountLink('en').find('a').attributes('href')).toBe(
      'https://docs.fazer.ai/en/docs/chatwoot/guides/scheduled-messages'
    );
  });

  it('does not show on a custom-branded installation', () => {
    customBranded.value = true;
    expect(mountLink('en').find('a').exists()).toBe(false);
  });
});
