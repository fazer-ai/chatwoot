import { flushPromises, mount } from '@vue/test-utils';
import WhatsappGroupsPage from '../WhatsappGroupsPage.vue';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';

const adminState = { admin: true };

vi.mock('vue-i18n', async () => {
  const actual = await vi.importActual('vue-i18n');
  return { ...actual, useI18n: () => ({ t: key => key }) };
});
vi.mock('dashboard/composables', () => ({ useAlert: vi.fn() }));
vi.mock('dashboard/composables/useAdmin', async () => {
  const { computed } = await vi.importActual('vue');
  return { useAdmin: () => ({ isAdmin: computed(() => adminState.admin) }) };
});
vi.mock('dashboard/api/whatsappGroups', () => ({
  default: { inboxGroups: vi.fn(), setInboxGroupRole: vi.fn() },
}));

const GROUPS = [
  { contact_id: 1, name: 'Hidden group', role: 'hidden', owner_inbox: null },
  { contact_id: 2, name: 'Owned here', role: 'owner', owner_inbox: null },
  {
    contact_id: 3,
    name: 'Owned elsewhere',
    role: 'hidden',
    owner_inbox: { id: 9, name: 'Other inbox' },
  },
];

const mountPage = async () => {
  WhatsappGroupsAPI.inboxGroups.mockResolvedValue({
    data: { payload: GROUPS },
  });
  const wrapper = mount(WhatsappGroupsPage, {
    props: { inbox: { id: 7 } },
    global: {
      stubs: {
        SettingsSection: { template: '<section><slot /></section>' },
        Avatar: true,
        NextButton: {
          props: ['label'],
          emits: ['click'],
          template: '<button @click="$emit(\'click\')">{{ label }}</button>',
        },
      },
    },
  });
  await flushPromises();
  return wrapper;
};

describe('WhatsappGroupsPage', () => {
  beforeEach(() => {
    adminState.admin = true;
    vi.clearAllMocks();
  });

  it('lists every group with where it is shown', async () => {
    const wrapper = await mountPage();
    const rows = wrapper.findAll('[data-testid="whatsapp-group-row"]');

    expect(rows).toHaveLength(3);
    expect(rows[0].text()).toContain(
      'INBOX_MGMT.WHATSAPP_GROUPS.STATUS.HIDDEN'
    );
    expect(rows[1].text()).toContain('INBOX_MGMT.WHATSAPP_GROUPS.STATUS.OWNER');
    expect(rows[2].text()).toContain(
      'INBOX_MGMT.WHATSAPP_GROUPS.STATUS.OWNED_BY'
    );
  });

  it('makes the inbox the owner of a hidden group', async () => {
    WhatsappGroupsAPI.setInboxGroupRole.mockResolvedValue({});
    const wrapper = await mountPage();

    await wrapper.findAll('button')[0].trigger('click');

    expect(WhatsappGroupsAPI.setInboxGroupRole).toHaveBeenCalledWith(
      7,
      1,
      'owner'
    );
  });

  it('hides a group the inbox owns', async () => {
    WhatsappGroupsAPI.setInboxGroupRole.mockResolvedValue({});
    const wrapper = await mountPage();

    await wrapper.findAll('button')[1].trigger('click');

    expect(WhatsappGroupsAPI.setInboxGroupRole).toHaveBeenCalledWith(
      7,
      2,
      'hidden'
    );
  });

  it('offers no change to an agent', async () => {
    adminState.admin = false;
    const wrapper = await mountPage();

    expect(wrapper.findAll('button')).toHaveLength(0);
  });
});
