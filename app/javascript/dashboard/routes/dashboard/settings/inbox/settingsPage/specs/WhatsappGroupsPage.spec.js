import { flushPromises, mount } from '@vue/test-utils';
import WhatsappGroupsPage from '../WhatsappGroupsPage.vue';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';
import { useAlert } from 'dashboard/composables';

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
    inboxGroup: vi.fn(),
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

  it('offers one switch per group, a blocked one included', async () => {
    const wrapper = await mountPage();
    const rows = rowsOf(wrapper);

    expect(rows).toHaveLength(4);
    expect(switchOf(rows[0]).attributes('aria-checked')).toBe('false');
    expect(switchOf(rows[1]).attributes('aria-checked')).toBe('true');
    expect(switchOf(rows[2]).attributes('aria-checked')).toBe('true');

    expect(rows[3].text()).toContain('INBOX_MGMT.WHATSAPP_GROUPS.BLOCKED');
    expect(switchOf(rows[3]).exists()).toBe(true);
  });

  it('turns a group on and off in this inbox', async () => {
    WhatsappGroupsAPI.setGroupShown.mockImplementation((_, contactId, shown) =>
      Promise.resolve({
        data: {
          payload: {
            ...GROUPS.find(g => g.contact_id === contactId),
            shown,
          },
        },
      })
    );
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

    expect(links).toEqual([false, false, true, false]);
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

  it('reads that one row again only after a change made in the modal is saved', async () => {
    const order = [];
    let save;
    WhatsappGroupsAPI.setGroupShown.mockImplementation(
      () =>
        new Promise(resolve => {
          save = () => {
            order.push('saved');
            resolve({ data: { payload: {} } });
          };
        })
    );
    WhatsappGroupsAPI.inboxGroup.mockImplementation(() => {
      order.push('row read');
      return Promise.resolve({
        data: { payload: { ...GROUPS[2], shown_elsewhere_count: 2 } },
      });
    });
    const wrapper = await mountPage();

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

    expect(order).toEqual(['saved', 'row read']);
    expect(WhatsappGroupsAPI.inboxGroup).toHaveBeenCalledWith(7, 3);
    expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenCalledTimes(1);
  });

  const alsoInCount = row =>
    row.find('[data-testid="whatsapp-group-also-in"]').exists()
      ? row
          .find('[data-testid="whatsapp-group-also-in"]')
          .attributes('data-count')
      : null;

  // The count follows the modal as soon as a change there is saved, so closing it shows the new
  // count at once, even while the row is still being read again.
  it('shows the new count on the row as soon as the modal closes, before the row is read again', async () => {
    WhatsappGroupsAPI.setGroupShown.mockResolvedValue({
      data: { payload: {} },
    });
    WhatsappGroupsAPI.inboxGroup.mockReturnValue(new Promise(() => {}));
    const wrapper = await mountPage();

    await rowsOf(wrapper)[2]
      .find('[data-testid="whatsapp-group-also-in"]')
      .trigger('click');
    await wrapper
      .findAll('[data-testid="whatsapp-group-elsewhere-row"]')[1]
      .find('button')
      .trigger('click');
    await flushPromises();
    wrapper.findComponent(stubs.Dialog).vm.close();
    await flushPromises();

    expect(alsoInCount(rowsOf(wrapper)[2])).toBe('2');
  });

  it('shows a group turned off everywhere as off here, before the row is read again', async () => {
    WhatsappGroupsAPI.disableEverywhere.mockResolvedValue({});
    WhatsappGroupsAPI.inboxGroup.mockReturnValue(new Promise(() => {}));
    const wrapper = await mountPage();

    await rowsOf(wrapper)[2]
      .find('[data-testid="whatsapp-group-also-in"]')
      .trigger('click');
    await wrapper.find('[data-testid="dialog-confirm"]').trigger('click');
    await flushPromises();

    expect(switchOf(rowsOf(wrapper)[2]).attributes('aria-checked')).toBe(
      'false'
    );
    expect(alsoInCount(rowsOf(wrapper)[2])).toBeNull();
  });

  // Turned off and on again in the same modal: back where it started.
  it('counts an inbox turned off and on again in the modal once', async () => {
    WhatsappGroupsAPI.setGroupShown.mockResolvedValue({
      data: { payload: {} },
    });
    WhatsappGroupsAPI.inboxGroup.mockReturnValue(new Promise(() => {}));
    const wrapper = await mountPage();

    await rowsOf(wrapper)[2]
      .find('[data-testid="whatsapp-group-also-in"]')
      .trigger('click');
    const toggle = () =>
      wrapper
        .findAll('[data-testid="whatsapp-group-elsewhere-row"]')[0]
        .find('button')
        .trigger('click');
    await toggle();
    await flushPromises();
    await toggle();
    await flushPromises();
    wrapper.findComponent(stubs.Dialog).vm.close();
    await flushPromises();

    expect(alsoInCount(rowsOf(wrapper)[2])).toBe('3');
  });

  // A failed save in the modal changes nothing, and a row that cannot be read again keeps what the
  // modal saved.
  it('keeps the count of what was saved when the row cannot be read again', async () => {
    WhatsappGroupsAPI.setGroupShown
      .mockResolvedValueOnce({ data: { payload: {} } })
      .mockRejectedValueOnce(new Error('boom'));
    WhatsappGroupsAPI.inboxGroup.mockRejectedValue(new Error('boom'));
    const wrapper = await mountPage();

    await rowsOf(wrapper)[2]
      .find('[data-testid="whatsapp-group-also-in"]')
      .trigger('click');
    const modalRows = wrapper.findAll(
      '[data-testid="whatsapp-group-elsewhere-row"]'
    );
    await modalRows[0].find('button').trigger('click');
    await flushPromises();
    await modalRows[1].find('button').trigger('click');
    await flushPromises();
    wrapper.findComponent(stubs.Dialog).vm.close();
    await flushPromises();

    expect(alsoInCount(rowsOf(wrapper)[2])).toBe('2');
  });

  // What changed in the modal shows on that row when it closes, without reading the list again.
  it('updates the count of the other inboxes on the row when the modal closes', async () => {
    WhatsappGroupsAPI.inboxGroup.mockResolvedValue({
      data: {
        payload: {
          ...GROUPS[2],
          shown_elsewhere_count: 1,
          shown_elsewhere: [],
        },
      },
    });
    const wrapper = await mountPage();

    await rowsOf(wrapper)[2]
      .find('[data-testid="whatsapp-group-also-in"]')
      .trigger('click');
    wrapper.findComponent(stubs.Dialog).vm.close();
    await flushPromises();

    expect(
      rowsOf(wrapper)[2]
        .find('[data-testid="whatsapp-group-also-in"]')
        .attributes('data-count')
    ).toBe('1');
    expect(rowsOf(wrapper)).toHaveLength(4);
    expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenCalledTimes(1);
  });

  it('turns the group off everywhere from the modal, and updates only its row', async () => {
    WhatsappGroupsAPI.disableEverywhere.mockResolvedValue({});
    WhatsappGroupsAPI.inboxGroup.mockResolvedValue({
      data: {
        payload: {
          ...GROUPS[2],
          shown: false,
          shown_elsewhere_count: 0,
          shown_elsewhere: [],
        },
      },
    });
    const wrapper = await mountPage();

    await rowsOf(wrapper)[2]
      .find('[data-testid="whatsapp-group-also-in"]')
      .trigger('click');
    await wrapper.find('[data-testid="dialog-confirm"]').trigger('click');
    await flushPromises();

    expect(WhatsappGroupsAPI.disableEverywhere).toHaveBeenCalledWith(7, 3);
    expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenCalledTimes(1);
    expect(switchOf(rowsOf(wrapper)[2]).attributes('aria-checked')).toBe(
      'false'
    );
  });

  // The administrator keeps their place: the list does not go away, does not say it is loading
  // and does not move while a switch is saved.
  it('changes only the row of the switch, in place, without reading the list again', async () => {
    let answer;
    WhatsappGroupsAPI.setGroupShown.mockImplementation(
      () =>
        new Promise(resolve => {
          answer = resolve;
        })
    );
    const wrapper = await mountPage();
    const names = () => rowsOf(wrapper).map(row => row.text());
    const before = names();

    await switchOf(rowsOf(wrapper)[0]).trigger('click');
    await flushPromises();

    expect(wrapper.text()).not.toContain('INBOX_MGMT.WHATSAPP_GROUPS.LOADING');
    expect(rowsOf(wrapper)).toHaveLength(4);
    expect(switchOf(rowsOf(wrapper)[0]).attributes('aria-checked')).toBe(
      'true'
    );

    answer({
      data: {
        payload: { ...GROUPS[0], shown: true, shown_elsewhere_count: 2 },
      },
    });
    await flushPromises();

    expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenCalledTimes(1);
    expect(names()).toHaveLength(before.length);
    expect(rowsOf(wrapper)[0].text()).toContain('Off here');
    expect(switchOf(rowsOf(wrapper)[0]).attributes('aria-checked')).toBe(
      'true'
    );
    expect(
      rowsOf(wrapper)[0]
        .find('[data-testid="whatsapp-group-also-in"]')
        .attributes('data-count')
    ).toBe('2');
  });

  it('puts the switch back and says so when saving fails', async () => {
    WhatsappGroupsAPI.setGroupShown.mockRejectedValue(new Error('boom'));
    const wrapper = await mountPage();

    await switchOf(rowsOf(wrapper)[1]).trigger('click');
    await flushPromises();

    expect(switchOf(rowsOf(wrapper)[1]).attributes('aria-checked')).toBe(
      'true'
    );
    expect(useAlert).toHaveBeenLastCalledWith(
      'INBOX_MGMT.WHATSAPP_GROUPS.SAVE_ERROR'
    );
    expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenCalledTimes(1);
  });

  it('searches the groups by name on the server', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    try {
      const wrapper = await mountPage();
      WhatsappGroupsAPI.inboxGroups.mockResolvedValue({
        data: { payload: [GROUPS[1]], meta: { has_more: false } },
      });

      await wrapper
        .find('[data-testid="whatsapp-groups-search"] input')
        .setValue('on h');
      vi.advanceTimersByTime(1000);
      await flushPromises();

      expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenLastCalledWith(7, {
        offset: 0,
        search: 'on h',
        onlyShown: false,
      });
      expect(rowsOf(wrapper).map(row => row.text())).toEqual([
        expect.stringContaining('On here'),
      ]);
    } finally {
      vi.useRealTimers();
    }
  });

  const filterTab = (wrapper, label) =>
    wrapper
      .findAll('[data-testid="whatsapp-groups-filter"] button')
      .find(button => button.text().includes(label));

  it('lists only the groups on here when asked', async () => {
    const wrapper = await mountPage();
    WhatsappGroupsAPI.inboxGroups.mockResolvedValue({
      data: { payload: [GROUPS[1], GROUPS[2]], meta: { has_more: false } },
    });

    await filterTab(wrapper, 'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN').trigger(
      'click'
    );
    await flushPromises();

    expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenLastCalledWith(7, {
      offset: 0,
      search: '',
      onlyShown: true,
    });
    expect(rowsOf(wrapper)).toHaveLength(2);
  });

  // Under "On", a group turned off no longer belongs to the list: its row goes at once, the others
  // stay where they are, and the list is not read again.
  it('drops a group turned off under the On filter, leaving the others in place', async () => {
    let answer;
    WhatsappGroupsAPI.setGroupShown.mockImplementation(
      () =>
        new Promise(resolve => {
          answer = resolve;
        })
    );
    const wrapper = await mountPage();
    WhatsappGroupsAPI.inboxGroups.mockResolvedValue({
      data: {
        payload: [GROUPS[1], GROUPS[2], GROUPS[3]],
        meta: { has_more: false },
      },
    });
    await filterTab(wrapper, 'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN').trigger(
      'click'
    );
    await flushPromises();

    await switchOf(rowsOf(wrapper)[1]).trigger('click');
    await flushPromises();

    expect(rowsOf(wrapper).map(row => row.text())).toEqual([
      expect.stringContaining('On here'),
      expect.stringContaining('Blocked'),
    ]);
    expect(wrapper.text()).not.toContain('INBOX_MGMT.WHATSAPP_GROUPS.LOADING');

    answer({ data: { payload: { ...GROUPS[2], shown: false } } });
    await flushPromises();

    expect(rowsOf(wrapper)).toHaveLength(2);
    expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenCalledTimes(2);
  });

  it('puts a group back in its place under the On filter when turning it off fails', async () => {
    WhatsappGroupsAPI.setGroupShown.mockRejectedValue(new Error('boom'));
    const wrapper = await mountPage();
    WhatsappGroupsAPI.inboxGroups.mockResolvedValue({
      data: {
        payload: [GROUPS[1], GROUPS[2], GROUPS[3]],
        meta: { has_more: false },
      },
    });
    await filterTab(wrapper, 'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN').trigger(
      'click'
    );
    await flushPromises();

    await switchOf(rowsOf(wrapper)[1]).trigger('click');
    await flushPromises();

    expect(rowsOf(wrapper).map(row => row.text())).toEqual([
      expect.stringContaining('On here'),
      expect.stringContaining('On here and elsewhere'),
      expect.stringContaining('Blocked'),
    ]);
    expect(switchOf(rowsOf(wrapper)[1]).attributes('aria-checked')).toBe(
      'true'
    );
  });

  // Turning the group off everywhere from the modal also turns it off here.
  it('drops a group the modal turned off here under the On filter', async () => {
    WhatsappGroupsAPI.disableEverywhere.mockResolvedValue({});
    WhatsappGroupsAPI.inboxGroup.mockResolvedValue({
      data: {
        payload: {
          ...GROUPS[2],
          shown: false,
          shown_elsewhere_count: 0,
          shown_elsewhere: [],
        },
      },
    });
    const wrapper = await mountPage();
    WhatsappGroupsAPI.inboxGroups.mockResolvedValue({
      data: {
        payload: [GROUPS[1], GROUPS[2], GROUPS[3]],
        meta: { has_more: false },
      },
    });
    await filterTab(wrapper, 'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN').trigger(
      'click'
    );
    await flushPromises();

    await rowsOf(wrapper)[1]
      .find('[data-testid="whatsapp-group-also-in"]')
      .trigger('click');
    await wrapper.find('[data-testid="dialog-confirm"]').trigger('click');
    await flushPromises();

    expect(rowsOf(wrapper).map(row => row.text())).toEqual([
      expect.stringContaining('On here'),
      expect.stringContaining('Blocked'),
    ]);
  });

  // Under "All" a group turned off stays: it still belongs to the list.
  it('keeps a group turned off under the All filter', async () => {
    WhatsappGroupsAPI.setGroupShown.mockResolvedValue({
      data: { payload: { ...GROUPS[1], shown: false } },
    });
    const wrapper = await mountPage();

    await switchOf(rowsOf(wrapper)[1]).trigger('click');
    await flushPromises();

    expect(rowsOf(wrapper)).toHaveLength(4);
    expect(switchOf(rowsOf(wrapper)[1]).attributes('aria-checked')).toBe(
      'false'
    );
  });

  // The server list shrank by the group turned off, so the next page starts after the rows still
  // listed: nothing skipped, nothing repeated.
  it('reads the next page from after the rows still listed once one was dropped', async () => {
    WhatsappGroupsAPI.setGroupShown.mockResolvedValue({
      data: { payload: { ...GROUPS[1], shown: false } },
    });
    const wrapper = await mountPage();
    WhatsappGroupsAPI.inboxGroups
      .mockResolvedValueOnce({
        data: { payload: [GROUPS[1], GROUPS[2]], meta: { has_more: true } },
      })
      .mockResolvedValueOnce({
        data: { payload: [GROUPS[3]], meta: { has_more: false } },
      });
    await filterTab(wrapper, 'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN').trigger(
      'click'
    );
    await flushPromises();

    await switchOf(rowsOf(wrapper)[0]).trigger('click');
    await flushPromises();
    await wrapper
      .findAll('button')
      .find(button => button.text() === 'INBOX_MGMT.WHATSAPP_GROUPS.LOAD_MORE')
      .trigger('click');
    await flushPromises();

    expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenLastCalledWith(7, {
      offset: 1,
      search: '',
      onlyShown: true,
    });
    expect(rowsOf(wrapper).map(row => row.text())).toEqual([
      expect.stringContaining('On here and elsewhere'),
      expect.stringContaining('Blocked'),
    ]);
  });

  // A filter keeps the rows on screen while it is read, instead of trading them for "Loading".
  it('keeps the list on screen while a filter is read', async () => {
    const wrapper = await mountPage();
    WhatsappGroupsAPI.inboxGroups.mockReturnValue(new Promise(() => {}));

    await wrapper
      .findAll('[data-testid="whatsapp-groups-filter"] button')
      .find(button =>
        button.text().includes('INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN')
      )
      .trigger('click');
    await flushPromises();

    expect(rowsOf(wrapper)).toHaveLength(4);
    expect(wrapper.text()).not.toContain('INBOX_MGMT.WHATSAPP_GROUPS.LOADING');
  });

  // A group that got activity moves up a page, so the next page can repeat one already shown.
  it('does not list a group twice when the next page repeats it', async () => {
    WhatsappGroupsAPI.inboxGroups
      .mockResolvedValueOnce({
        data: { payload: GROUPS.slice(0, 2), meta: { has_more: true } },
      })
      .mockResolvedValueOnce({
        data: { payload: GROUPS.slice(1, 3), meta: { has_more: false } },
      });
    const wrapper = mount(WhatsappGroupsPage, {
      props: { inbox: { id: 7 } },
      global: { stubs },
    });
    await flushPromises();

    await wrapper
      .findAll('button')
      .find(button => button.text() === 'INBOX_MGMT.WHATSAPP_GROUPS.LOAD_MORE')
      .trigger('click');
    await flushPromises();

    expect(rowsOf(wrapper).map(row => row.text())).toEqual([
      expect.stringContaining('Off here'),
      expect.stringContaining('On here'),
      expect.stringContaining('On here and elsewhere'),
    ]);
  });

  // Switching the filter twice quickly: the answer to the first, arriving last, is dropped.
  it('keeps the answer to the newest filter when an older one arrives later', async () => {
    const wrapper = await mountPage();
    let answerFirst;
    WhatsappGroupsAPI.inboxGroups
      .mockReturnValueOnce(
        new Promise(resolve => {
          answerFirst = resolve;
        })
      )
      .mockResolvedValueOnce({
        data: { payload: [GROUPS[0]], meta: { has_more: false } },
      });
    const tab = label =>
      wrapper
        .findAll('[data-testid="whatsapp-groups-filter"] button')
        .find(button => button.text().includes(label));

    await tab('INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN').trigger('click');
    await tab('INBOX_MGMT.WHATSAPP_GROUPS.FILTER.ALL').trigger('click');
    await flushPromises();
    answerFirst({
      data: { payload: [GROUPS[1], GROUPS[2]], meta: { has_more: false } },
    });
    await flushPromises();

    expect(rowsOf(wrapper).map(row => row.text())).toEqual([
      expect.stringContaining('Off here'),
    ]);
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

  // While the save of a dropped group is on its way the server still lists it: the next page starts
  // after it too, and it does not come back from that page.
  it('counts a group still being turned off when reading the next page', async () => {
    WhatsappGroupsAPI.setGroupShown.mockReturnValue(new Promise(() => {}));
    const wrapper = await mountPage();
    WhatsappGroupsAPI.inboxGroups
      .mockResolvedValueOnce({
        data: { payload: [GROUPS[1], GROUPS[2]], meta: { has_more: true } },
      })
      .mockResolvedValueOnce({
        data: { payload: [GROUPS[1], GROUPS[3]], meta: { has_more: false } },
      });
    await wrapper
      .findAll('[data-testid="whatsapp-groups-filter"] button')
      .find(button =>
        button.text().includes('INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN')
      )
      .trigger('click');
    await flushPromises();

    await switchOf(rowsOf(wrapper)[0]).trigger('click');
    await flushPromises();
    await wrapper
      .findAll('button')
      .find(button => button.text() === 'INBOX_MGMT.WHATSAPP_GROUPS.LOAD_MORE')
      .trigger('click');
    await flushPromises();

    expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenLastCalledWith(7, {
      offset: 2,
      search: '',
      onlyShown: true,
    });
    expect(rowsOf(wrapper).map(row => row.text())).toEqual([
      expect.stringContaining('On here and elsewhere'),
      expect.stringContaining('Blocked'),
    ]);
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

    expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenLastCalledWith(7, {
      offset: 1,
      search: '',
      onlyShown: false,
    });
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
