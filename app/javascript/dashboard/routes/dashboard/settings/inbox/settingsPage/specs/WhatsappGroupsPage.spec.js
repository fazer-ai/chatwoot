import { flushPromises, mount } from '@vue/test-utils';
import WhatsappGroupsPage from '../WhatsappGroupsPage.vue';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';

const adminState = { admin: true };
const dispatch = vi.fn();

vi.mock('vue-i18n', async () => {
  const actual = await vi.importActual('vue-i18n');
  return { ...actual, useI18n: () => ({ t: key => key }) };
});
vi.mock('vuex', async () => {
  const actual = await vi.importActual('vuex');
  return { ...actual, useStore: () => ({ dispatch }) };
});
vi.mock('dashboard/composables', () => ({ useAlert: vi.fn() }));
vi.mock('dashboard/composables/useAdmin', async () => {
  const { computed } = await vi.importActual('vue');
  return { useAdmin: () => ({ isAdmin: computed(() => adminState.admin) }) };
});
vi.mock('dashboard/api/whatsappGroups', () => ({
  default: { inboxGroups: vi.fn(), setGroupShown: vi.fn() },
}));

const GROUPS = [
  { contact_id: 1, name: 'Hidden group', shown_here: false },
  { contact_id: 2, name: 'Shown here', shown_here: true },
  {
    contact_id: 3,
    name: 'Shown elsewhere',
    shown_here: false,
    shown_elsewhere: true,
    owner_inbox: { id: 9, name: 'Other inbox' },
  },
  {
    contact_id: 4,
    name: 'Shown where I cannot see',
    shown_here: false,
    shown_elsewhere: true,
    owner_inbox: null,
  },
  { contact_id: 5, name: 'Left', shown_here: false, left: true },
  { contact_id: 6, name: 'Blocked', shown_here: false, blocked: true },
  {
    contact_id: 7,
    name: 'Blocked here',
    shown_here: false,
    blocked: true,
    owner_here: true,
  },
];

const stubs = {
  SettingsSection: { template: '<section><slot /></section>' },
  Avatar: true,
  NextButton: {
    props: ['label'],
    emits: ['click'],
    template: '<button @click="$emit(\'click\')">{{ label }}</button>',
  },
};

const mountPage = async (inbox = { id: 7 }) => {
  WhatsappGroupsAPI.inboxGroups.mockResolvedValue({
    data: { payload: GROUPS },
  });
  const wrapper = mount(WhatsappGroupsPage, {
    props: { inbox },
    global: { stubs },
  });
  await flushPromises();
  return wrapper;
};

const rowsOf = wrapper => wrapper.findAll('[data-testid="whatsapp-group-row"]');
const switchOf = row => row.find('[data-testid="whatsapp-group-shown"] button');

describe('WhatsappGroupsPage', () => {
  beforeEach(() => {
    adminState.admin = true;
    vi.clearAllMocks();
  });

  it('offers one switch per group, the move for a group shown in another inbox, and nothing for a group the number left', async () => {
    const wrapper = await mountPage();
    const rows = rowsOf(wrapper);

    expect(rows).toHaveLength(7);
    expect(switchOf(rows[0]).attributes('aria-checked')).toBe('false');
    expect(switchOf(rows[1]).attributes('aria-checked')).toBe('true');

    expect(switchOf(rows[2]).exists()).toBe(false);
    expect(rows[2].text()).toContain('INBOX_MGMT.WHATSAPP_GROUPS.SHOWN_IN');
    expect(rows[2].text()).toContain('INBOX_MGMT.WHATSAPP_GROUPS.BRING_HERE');
    expect(rows[3].text()).toContain(
      'INBOX_MGMT.WHATSAPP_GROUPS.SHOWN_ELSEWHERE'
    );

    expect(switchOf(rows[4]).exists()).toBe(false);
    expect(rows[4].findAll('button')).toHaveLength(0);
    expect(rows[4].text()).toContain('INBOX_MGMT.WHATSAPP_GROUPS.LEFT');
  });

  it('offers nothing to show a blocked group, and lets the inbox set to show it turn it off', async () => {
    WhatsappGroupsAPI.setGroupShown.mockResolvedValue({});
    const wrapper = await mountPage();
    const blocked = rowsOf(wrapper)[5];
    const blockedHere = rowsOf(wrapper)[6];

    expect(blocked.findAll('button')).toHaveLength(0);
    expect(blocked.text()).toContain('INBOX_MGMT.WHATSAPP_GROUPS.BLOCKED');

    expect(blockedHere.text()).toContain('INBOX_MGMT.WHATSAPP_GROUPS.BLOCKED');
    expect(switchOf(blockedHere).attributes('aria-checked')).toBe('true');
    await switchOf(blockedHere).trigger('click');
    await flushPromises();
    expect(WhatsappGroupsAPI.setGroupShown).toHaveBeenLastCalledWith(
      7,
      7,
      false
    );
  });

  it('shows a hidden group, and hides a shown one', async () => {
    WhatsappGroupsAPI.setGroupShown.mockResolvedValue({});
    const wrapper = await mountPage();

    await switchOf(rowsOf(wrapper)[0]).trigger('click');
    await flushPromises();
    expect(WhatsappGroupsAPI.setGroupShown).toHaveBeenLastCalledWith(
      7,
      1,
      true
    );

    await switchOf(rowsOf(wrapper)[1]).trigger('click');
    await flushPromises();
    expect(WhatsappGroupsAPI.setGroupShown).toHaveBeenLastCalledWith(
      7,
      2,
      false
    );
  });

  it('brings a group shown in another inbox here', async () => {
    WhatsappGroupsAPI.setGroupShown.mockResolvedValue({});
    const wrapper = await mountPage();

    await wrapper
      .find('[data-testid="whatsapp-group-bring-here"]')
      .trigger('click');

    expect(WhatsappGroupsAPI.setGroupShown).toHaveBeenCalledWith(7, 3, true);
  });

  it('turns showing new groups on and off through the inbox', async () => {
    const wrapper = await mountPage({
      id: 7,
      whatsapp_groups_auto_show: false,
    });
    const autoShow = wrapper.find(
      '[data-testid="whatsapp-groups-auto-show"] button'
    );

    expect(autoShow.attributes('aria-checked')).toBe('false');
    await autoShow.trigger('click');

    expect(dispatch).toHaveBeenCalledWith('inboxes/updateInbox', {
      id: 7,
      formData: false,
      whatsapp_groups_auto_show: true,
    });

    await wrapper.setProps({
      inbox: { id: 7, whatsapp_groups_auto_show: true },
    });
    await autoShow.trigger('click');

    expect(dispatch).toHaveBeenLastCalledWith('inboxes/updateInbox', {
      id: 7,
      formData: false,
      whatsapp_groups_auto_show: false,
    });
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
      global: { stubs },
    });
    await flushPromises();
    const loadMore = wrapper
      .findAll('button')
      .find(button => button.text() === 'INBOX_MGMT.WHATSAPP_GROUPS.LOAD_MORE');

    await loadMore.trigger('click');
    await flushPromises();

    expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenLastCalledWith(7, 2);
    expect(rowsOf(wrapper)).toHaveLength(2);
  });

  it('offers no change to an agent', async () => {
    adminState.admin = false;
    const wrapper = await mountPage();

    expect(switchOf(rowsOf(wrapper)[0]).attributes('disabled')).toBeDefined();
    expect(
      wrapper
        .find('[data-testid="whatsapp-groups-auto-show"] button')
        .attributes('disabled')
    ).toBeDefined();
    expect(
      wrapper.find('[data-testid="whatsapp-group-bring-here"]').exists()
    ).toBe(false);
  });
});
