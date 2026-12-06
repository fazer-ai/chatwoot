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
  default: {
    inboxGroups: vi.fn(),
    setGroupShown: vi.fn(),
    disableEverywhere: vi.fn(),
  },
}));

const none = { shown_elsewhere_count: 0, shown_elsewhere: [] };
const GROUPS = [
  { contact_id: 1, name: 'Off here', shown: false, ...none },
  { contact_id: 2, name: 'On here', shown: true, ...none },
  {
    contact_id: 3,
    name: 'On here and elsewhere',
    shown: true,
    shown_elsewhere_count: 3,
    shown_elsewhere: [
      { id: 9, name: 'Sales', phone_number: '+5511900000101' },
      { id: 10, name: 'Support', phone_number: null },
    ],
  },
  { contact_id: 5, name: 'Left', shown: false, left: true, ...none },
  { contact_id: 6, name: 'Blocked', shown: true, blocked: true, ...none },
];

const stubs = {
  SettingsSection: { template: '<section><slot /></section>' },
  Avatar: true,
  // The native dialog is not rendered by jsdom: its content and buttons are.
  Dialog: {
    props: ['title', 'confirmButtonLabel', 'showConfirmButton'],
    emits: ['confirm', 'close'],
    methods: {
      open() {},
      close() {
        this.$emit('close');
      },
    },
    template:
      '<div data-testid="dialog"><slot /><button v-if="showConfirmButton" data-testid="dialog-confirm" @click="$emit(\'confirm\')">{{ confirmButtonLabel }}</button></div>',
  },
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

  it('offers one switch per group, and nothing for a group the number left', async () => {
    const wrapper = await mountPage();
    const rows = rowsOf(wrapper);

    expect(rows).toHaveLength(5);
    expect(switchOf(rows[0]).attributes('aria-checked')).toBe('false');
    expect(switchOf(rows[1]).attributes('aria-checked')).toBe('true');
    expect(switchOf(rows[2]).attributes('aria-checked')).toBe('true');

    expect(switchOf(rows[3]).exists()).toBe(false);
    expect(rows[3].text()).toContain('INBOX_MGMT.WHATSAPP_GROUPS.LEFT');

    expect(rows[4].text()).toContain('INBOX_MGMT.WHATSAPP_GROUPS.BLOCKED');
    expect(switchOf(rows[4]).exists()).toBe(true);
  });

  it('turns a group on and off in this inbox', async () => {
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

  it('links to the other inboxes only for a group on elsewhere', async () => {
    const wrapper = await mountPage();
    const links = rowsOf(wrapper).map(row =>
      row.find('[data-testid="whatsapp-group-also-in"]').exists()
    );

    expect(links).toEqual([false, false, true, false, false]);
  });

  it('lists the other inboxes in the modal, counts the ones the viewer cannot see, and turns one off there', async () => {
    WhatsappGroupsAPI.setGroupShown.mockResolvedValue({});
    const wrapper = await mountPage();

    await rowsOf(wrapper)[2]
      .find('[data-testid="whatsapp-group-also-in"]')
      .trigger('click');
    const modalRows = wrapper.findAll(
      '[data-testid="whatsapp-group-elsewhere-row"]'
    );

    expect(
      modalRows.map(r =>
        r.find('[data-testid="whatsapp-group-elsewhere-name"]').text()
      )
    ).toEqual(['Sales', 'Support']);
    expect(
      wrapper
        .find('[data-testid="whatsapp-group-elsewhere-hidden-count"]')
        .text()
    ).toContain('INBOX_MGMT.WHATSAPP_GROUPS.ELSEWHERE.NOT_VISIBLE');

    await modalRows[1].find('button').trigger('click');
    await flushPromises();

    expect(WhatsappGroupsAPI.setGroupShown).toHaveBeenLastCalledWith(
      10,
      3,
      false
    );
    expect(
      wrapper
        .findAll('[data-testid="whatsapp-group-elsewhere-row"] button')[1]
        .attributes('aria-checked')
    ).toBe('false');
  });

  it('shows each other inbox with its number under the name, and no number line when there is none', async () => {
    const wrapper = await mountPage();

    await rowsOf(wrapper)[2]
      .find('[data-testid="whatsapp-group-also-in"]')
      .trigger('click');
    const modalRows = wrapper.findAll(
      '[data-testid="whatsapp-group-elsewhere-row"]'
    );

    expect(
      modalRows.map(r =>
        r.find('[data-testid="whatsapp-group-elsewhere-phone"]').exists()
          ? r.find('[data-testid="whatsapp-group-elsewhere-phone"]').text()
          : null
      )
    ).toEqual(['+5511900000101', null]);
  });

  it('ties each number to its own switch and keeps it left-to-right, with no description for an inbox without one', async () => {
    const wrapper = await mountPage();

    await rowsOf(wrapper)[2]
      .find('[data-testid="whatsapp-group-also-in"]')
      .trigger('click');
    const [withNumber, withoutNumber] = wrapper.findAll(
      '[data-testid="whatsapp-group-elsewhere-row"]'
    );

    const phone = withNumber.find(
      '[data-testid="whatsapp-group-elsewhere-phone"]'
    );
    expect(phone.attributes('dir')).toBe('ltr');
    expect(phone.attributes('id')).toBeTruthy();
    expect(
      withNumber.find('button[role="switch"]').attributes('aria-describedby')
    ).toBe(phone.attributes('id'));
    expect(withNumber.attributes('dir')).toBeUndefined();

    expect(
      withoutNumber.find('button[role="switch"]').attributes('aria-describedby')
    ).toBeUndefined();
  });

  it('reads the list again only after a change made in the modal is saved', async () => {
    const order = [];
    let save;
    WhatsappGroupsAPI.setGroupShown.mockImplementation(
      () =>
        new Promise(resolve => {
          save = () => {
            order.push('saved');
            resolve({});
          };
        })
    );
    const wrapper = await mountPage();
    WhatsappGroupsAPI.inboxGroups.mockImplementation(() => {
      order.push('reloaded');
      return Promise.resolve({ data: { payload: GROUPS } });
    });

    await rowsOf(wrapper)[2]
      .find('[data-testid="whatsapp-group-also-in"]')
      .trigger('click');
    await wrapper
      .findAll('[data-testid="whatsapp-group-elsewhere-row"]')[1]
      .find('button')
      .trigger('click');
    wrapper.findComponent(stubs.Dialog).vm.close();
    await flushPromises();
    save();
    await flushPromises();

    expect(order).toEqual(['saved', 'reloaded']);
  });

  it('turns the group off everywhere from the modal, and reloads the list', async () => {
    WhatsappGroupsAPI.disableEverywhere.mockResolvedValue({});
    const wrapper = await mountPage();

    await rowsOf(wrapper)[2]
      .find('[data-testid="whatsapp-group-also-in"]')
      .trigger('click');
    await wrapper.find('[data-testid="dialog-confirm"]').trigger('click');
    await flushPromises();

    expect(WhatsappGroupsAPI.disableEverywhere).toHaveBeenCalledWith(7, 3);
    expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenCalledTimes(2);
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
    await rowsOf(wrapper)[2]
      .find('[data-testid="whatsapp-group-also-in"]')
      .trigger('click');
    expect(wrapper.find('[data-testid="dialog-confirm"]').exists()).toBe(false);
    expect(
      wrapper
        .find('[data-testid="whatsapp-group-elsewhere-row"] button')
        .attributes('disabled')
    ).toBeDefined();
  });
});
