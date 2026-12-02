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
  {
    contact_id: 4,
    name: 'Owned where I cannot see',
    role: 'hidden',
    shown_elsewhere: true,
    owner_inbox: null,
  },
  { contact_id: 5, name: 'Left', role: 'hidden', left: true },
  { contact_id: 6, name: 'Blocked', role: 'owner', shown_here: false },
].map(group => ({ can_reply: true, ...group }));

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

    expect(rows).toHaveLength(6);
    expect(rows[0].text()).toContain(
      'INBOX_MGMT.WHATSAPP_GROUPS.STATUS.HIDDEN'
    );
    expect(rows[1].text()).toContain('INBOX_MGMT.WHATSAPP_GROUPS.STATUS.OWNER');
    expect(rows[2].text()).toContain(
      'INBOX_MGMT.WHATSAPP_GROUPS.STATUS.OWNED_BY'
    );
    expect(rows[3].text()).toContain(
      'INBOX_MGMT.WHATSAPP_GROUPS.STATUS.OWNED_ELSEWHERE'
    );
    expect(rows[4].text()).toContain('INBOX_MGMT.WHATSAPP_GROUPS.STATUS.LEFT');
    // A number that left can only stay hidden.
    const leftOptions = rows[4].findAll('option');
    expect(leftOptions[1].attributes('disabled')).toBeDefined();
    expect(leftOptions[2].attributes('disabled')).toBeDefined();
    expect(rows[5].text()).toContain(
      'INBOX_MGMT.WHATSAPP_GROUPS.STATUS.HIDDEN'
    );
  });

  it('loads the next page of groups on request', async () => {
    WhatsappGroupsAPI.inboxGroups
      .mockResolvedValueOnce({
        data: { payload: GROUPS.slice(0, 1), meta: { has_more: true } },
      })
      .mockResolvedValueOnce({
        data: { payload: GROUPS.slice(1, 2), meta: { has_more: false } },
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
    const loadMore = wrapper
      .findAll('button')
      .find(button => button.text() === 'INBOX_MGMT.WHATSAPP_GROUPS.LOAD_MORE');

    await loadMore.trigger('click');
    await flushPromises();

    expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenLastCalledWith(7, 2);
    expect(wrapper.findAll('[data-testid="whatsapp-group-row"]')).toHaveLength(
      2
    );
  });

  const roleSelect = (wrapper, index) =>
    wrapper.findAll('[data-testid="whatsapp-group-role"] select')[index];

  it('makes the inbox the owner of a hidden group', async () => {
    WhatsappGroupsAPI.setInboxGroupRole.mockResolvedValue({});
    const wrapper = await mountPage();

    await roleSelect(wrapper, 0).setValue('owner');

    expect(WhatsappGroupsAPI.setInboxGroupRole).toHaveBeenCalledWith(
      7,
      1,
      'owner'
    );
  });

  it('hides a group the inbox owns', async () => {
    WhatsappGroupsAPI.setInboxGroupRole.mockResolvedValue({});
    const wrapper = await mountPage();

    await roleSelect(wrapper, 1).setValue('hidden');

    expect(WhatsappGroupsAPI.setInboxGroupRole).toHaveBeenCalledWith(
      7,
      2,
      'hidden'
    );
  });

  it('sets a member inbox to reply, which the owner cannot be', async () => {
    WhatsappGroupsAPI.setInboxGroupRole.mockResolvedValue({});
    const wrapper = await mountPage();

    expect(
      roleSelect(wrapper, 1).findAll('option')[2].attributes('disabled')
    ).toBeDefined();
    expect(
      roleSelect(wrapper, 0).findAll('option')[2].attributes('disabled')
    ).toBeUndefined();
    await roleSelect(wrapper, 0).setValue('reply');

    expect(WhatsappGroupsAPI.setInboxGroupRole).toHaveBeenCalledWith(
      7,
      1,
      'reply'
    );
  });

  it('offers no reply on a provider that cannot send under the reserved id', async () => {
    WhatsappGroupsAPI.inboxGroups.mockResolvedValueOnce({
      data: {
        payload: [{ ...GROUPS[0], can_reply: false }],
        meta: { page: 1, has_more: false },
      },
    });
    const wrapper = await mountPage();

    expect(
      roleSelect(wrapper, 0).findAll('option')[2].attributes('disabled')
    ).toBeDefined();
  });

  it('offers no change to an agent', async () => {
    adminState.admin = false;
    const wrapper = await mountPage();

    expect(wrapper.find('[data-testid="whatsapp-group-role"]').exists()).toBe(
      false
    );
  });
});
