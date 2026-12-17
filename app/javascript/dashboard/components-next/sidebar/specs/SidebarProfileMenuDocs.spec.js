import { describe, it, expect, vi } from 'vitest';
import { defineComponent } from 'vue';
import { mount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import SidebarProfileMenu from '../SidebarProfileMenu.vue';

// The profile menu's "Docs" item opens the Chatwoot fazer.ai section of docs.fazer.ai, in the
// interface's language, instead of Chatwoot's own help center.

vi.mock('dashboard/composables/store', () => ({
  useMapGetter: getter => {
    const values = {
      getCurrentUser: { type: 'User', available_name: 'Ana', email: 'a@b.c' },
      getCurrentUserAvailability: 'online',
      'inboxes/getInboxes': [],
      getCurrentAccountId: 1,
      'globalConfig/get': {},
      'accounts/isFeatureEnabledonAccount': () => false,
    };
    return { value: values[getter] };
  },
}));

vi.mock('dashboard/composables/useUISettings', () => ({
  useUISettings: () => ({ uiSettings: { value: {} } }),
}));

const passThrough = name =>
  defineComponent({ name, template: '<div><slot /></div>' });

const DropdownItemStub = defineComponent({
  name: 'DropdownItem',
  // eslint-disable-next-line vue/no-unused-properties
  props: { label: String, link: [String, Object], target: String },
  template: '<div class="DropdownItem-stub" />',
});

const docsItem = locale => {
  const wrapper = mount(SidebarProfileMenu, {
    global: {
      plugins: [createI18n({ legacy: false, locale, messages: {} })],
      stubs: {
        DropdownContainer: passThrough('DropdownContainer'),
        DropdownBody: passThrough('DropdownBody'),
        DropdownSeparator: true,
        DropdownItem: DropdownItemStub,
        CustomBrandPolicyWrapper: passThrough('CustomBrandPolicyWrapper'),
        SidebarProfileMenuStatus: true,
        Avatar: true,
      },
    },
  });
  return wrapper
    .findAllComponents(DropdownItemStub)
    .find(item => item.props('label') === 'SIDEBAR_ITEMS.DOCS');
};

describe('SidebarProfileMenu docs item', () => {
  it('opens the Chatwoot fazer.ai docs in Portuguese at the docs root', () => {
    const item = docsItem('pt_BR');
    expect(item.props('link')).toBe('https://docs.fazer.ai/docs/chatwoot');
    expect(item.props('target')).toBe('_blank');
  });

  it('opens the English docs for any other language', () => {
    expect(docsItem('en').props('link')).toBe(
      'https://docs.fazer.ai/en/docs/chatwoot'
    );
    expect(docsItem('es').props('link')).toBe(
      'https://docs.fazer.ai/en/docs/chatwoot'
    );
  });
});
