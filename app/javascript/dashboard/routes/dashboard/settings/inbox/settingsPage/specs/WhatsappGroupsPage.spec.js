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
    bulkSetShown: vi.fn(),
    bulkStatus: vi.fn(),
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
    props: {
      title: { type: String, default: '' },
      description: { type: String, default: '' },
      confirmButtonLabel: { type: String, default: '' },
      // As in the real dialog.
      showConfirmButton: { type: Boolean, default: true },
    },
    emits: ['confirm', 'close'],
    methods: {
      open() {},
      close() {
        this.$emit('close');
      },
    },
    template:
      '<div data-testid="dialog"><p data-testid="dialog-description">{{ description }}</p><slot /><button v-if="showConfirmButton" data-testid="dialog-confirm" @click="$emit(\'confirm\')">{{ confirmButtonLabel }}</button></div>',
  },
  NextButton: {
    props: ['label'],
    emits: ['click'],
    template: '<button @click="$emit(\'click\')">{{ label }}</button>',
  },
  PaginationFooter: {
    props: ['currentPage', 'totalItems', 'itemsPerPage'],
    emits: ['update:currentPage'],
    template:
      '<nav :data-page="currentPage" :data-total="totalItems" :data-per-page="itemsPerPage"><button data-testid="page-2" @click="$emit(\'update:currentPage\', 2)">2</button></nav>',
  },
};

const META = { page: 1, per_page: 25, total: 4, shown_total: 3 };
const listOf = (payload, meta = {}) => ({
  data: { payload, meta: { ...META, ...meta } },
});

const mountPage = async (inbox = { id: 7 }, meta = {}) => {
  WhatsappGroupsAPI.inboxGroups.mockResolvedValue(listOf(GROUPS, meta));
  const wrapper = mount(WhatsappGroupsPage, {
    props: { inbox },
    global: { stubs },
  });
  await flushPromises();
  return wrapper;
};

// The test environment has no browser storage of its own.
const useMemoryStorage = () => {
  const items = new Map();
  Object.defineProperty(window, 'localStorage', {
    configurable: true,
    value: {
      getItem: key => (items.has(key) ? items.get(key) : null),
      setItem: (key, value) => items.set(key, String(value)),
      removeItem: key => items.delete(key),
    },
  });
};

const rowsOf = wrapper => wrapper.findAll('[data-testid="whatsapp-group-row"]');
const switchOf = row => row.find('[data-testid="whatsapp-group-shown"] button');

describe('WhatsappGroupsPage', () => {
  beforeEach(() => {
    adminState.admin = true;
    vi.clearAllMocks();
    WhatsappGroupsAPI.bulkStatus.mockResolvedValue({ data: { payload: null } });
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

  const filterTab = (wrapper, label) =>
    wrapper
      .findAll('[data-testid="whatsapp-groups-filter"] button')
      .find(button => button.text().includes(label));
  const searchFor = async (wrapper, text) => {
    await wrapper
      .find('[data-testid="whatsapp-groups-search"] input')
      .setValue(text);
    await vi.advanceTimersByTimeAsync(1000);
    await flushPromises();
  };

  describe('the list', () => {
    afterEach(() => vi.useRealTimers());

    it('reads the first page and shows the totals of the search on the filters', async () => {
      const wrapper = await mountPage();

      expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenCalledWith(7, {
        page: 1,
        search: '',
        onlyShown: false,
      });
      expect(
        filterTab(wrapper, 'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.ALL').text()
      ).toContain('(4)');
      expect(
        filterTab(wrapper, 'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN').text()
      ).toContain('(3)');
      const footer = wrapper.find('[data-testid="whatsapp-groups-pagination"]');
      expect(footer.attributes('data-total')).toBe('4');
      expect(footer.attributes('data-per-page')).toBe('25');
    });

    it('goes to another page on the footer', async () => {
      const wrapper = await mountPage(undefined, { total: 30 });
      WhatsappGroupsAPI.inboxGroups.mockResolvedValue(
        listOf([GROUPS[0]], { page: 2, total: 30 })
      );

      await wrapper.find('[data-testid="page-2"]').trigger('click');
      await flushPromises();

      expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenLastCalledWith(7, {
        page: 2,
        search: '',
        onlyShown: false,
      });
      expect(rowsOf(wrapper)).toHaveLength(1);
      expect(
        wrapper
          .find('[data-testid="whatsapp-groups-pagination"]')
          .attributes('data-page')
      ).toBe('2');
    });

    it('searches every group on the server, from the first page, and says how many it found', async () => {
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
      const wrapper = await mountPage(undefined, { total: 30 });
      await wrapper.find('[data-testid="page-2"]').trigger('click');
      await flushPromises();
      WhatsappGroupsAPI.inboxGroups.mockResolvedValue(
        listOf([GROUPS[1]], { total: 1, shown_total: 1 })
      );

      await searchFor(wrapper, 'on h');

      const searched = WhatsappGroupsAPI.inboxGroups.mock.calls.filter(
        ([, params]) => params.search === 'on h'
      );
      expect(searched.map(([, params]) => params.page)).toEqual([1]);
      expect(rowsOf(wrapper).map(row => row.text())).toEqual([
        expect.stringContaining('On here'),
      ]);
      expect(wrapper.find('[data-testid="whatsapp-groups-found"]').text()).toBe(
        'INBOX_MGMT.WHATSAPP_GROUPS.FOUND'
      );
      expect(
        wrapper
          .find('[data-testid="whatsapp-groups-pagination"]')
          .attributes('data-page')
      ).toBe('1');
    });

    it('lists only the groups on here from the first page, counted by the shown total', async () => {
      const wrapper = await mountPage(undefined, { total: 30 });
      await wrapper.find('[data-testid="page-2"]').trigger('click');
      await flushPromises();
      WhatsappGroupsAPI.inboxGroups.mockResolvedValue(
        listOf([GROUPS[1], GROUPS[2]], { shown_total: 2 })
      );

      await filterTab(
        wrapper,
        'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN'
      ).trigger('click');
      await flushPromises();

      expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenLastCalledWith(7, {
        page: 1,
        search: '',
        onlyShown: true,
      });
      expect(rowsOf(wrapper)).toHaveLength(2);
      expect(
        wrapper
          .find('[data-testid="whatsapp-groups-pagination"]')
          .attributes('data-total')
      ).toBe('2');
    });

    it('keeps a group turned off under Shown in its place, off, until the list changes', async () => {
      WhatsappGroupsAPI.setGroupShown.mockResolvedValue({
        data: { payload: { ...GROUPS[1], shown: false } },
      });
      const wrapper = await mountPage();
      WhatsappGroupsAPI.inboxGroups.mockResolvedValue(
        listOf([GROUPS[1], GROUPS[2]], { shown_total: 2 })
      );
      await filterTab(
        wrapper,
        'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN'
      ).trigger('click');
      await flushPromises();
      const calls = WhatsappGroupsAPI.inboxGroups.mock.calls.length;

      await switchOf(rowsOf(wrapper)[0]).trigger('click');
      await flushPromises();

      expect(rowsOf(wrapper)).toHaveLength(2);
      expect(switchOf(rowsOf(wrapper)[0]).attributes('aria-checked')).toBe(
        'false'
      );
      expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenCalledTimes(calls);
      expect(
        filterTab(wrapper, 'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN').text()
      ).toContain('(1)');
      expect(
        wrapper
          .find('[data-testid="whatsapp-groups-pagination"]')
          .attributes('data-total')
      ).toBe('2');
    });

    it('takes a group turned off everywhere out of the Shown total', async () => {
      WhatsappGroupsAPI.disableEverywhere.mockResolvedValue({});
      WhatsappGroupsAPI.inboxGroup.mockResolvedValue({
        data: { payload: { ...GROUPS[2], shown: false, ...none } },
      });
      const wrapper = await mountPage();

      await rowsOf(wrapper)[2]
        .find('[data-testid="whatsapp-group-also-in"]')
        .trigger('click');
      await wrapper
        .findAll('[data-testid="dialog-confirm"]')
        .find(button => button.text().includes('ELSEWHERE.DISABLE_ALL'))
        .trigger('click');
      await flushPromises();

      expect(
        filterTab(wrapper, 'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN').text()
      ).toContain('(2)');
    });

    it('leaves the Shown total of a newer search alone when an older switch lands', async () => {
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
      let answer;
      WhatsappGroupsAPI.setGroupShown.mockImplementation(
        () =>
          new Promise(resolve => {
            answer = resolve;
          })
      );
      const wrapper = await mountPage();

      await switchOf(rowsOf(wrapper)[1]).trigger('click');
      WhatsappGroupsAPI.inboxGroups.mockResolvedValue(
        listOf([GROUPS[1]], { total: 1, shown_total: 1 })
      );
      await searchFor(wrapper, 'on h');
      answer({ data: { payload: { ...GROUPS[1], shown: false } } });
      await flushPromises();

      expect(
        filterTab(wrapper, 'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN').text()
      ).toContain('(1)');
    });

    it('keeps a group the modal turned off everywhere in its place under Shown', async () => {
      WhatsappGroupsAPI.disableEverywhere.mockResolvedValue({});
      WhatsappGroupsAPI.inboxGroup.mockResolvedValue({
        data: { payload: { ...GROUPS[2], shown: false, ...none } },
      });
      const wrapper = await mountPage();
      WhatsappGroupsAPI.inboxGroups.mockResolvedValue(
        listOf([GROUPS[1], GROUPS[2]], { shown_total: 2 })
      );
      await filterTab(
        wrapper,
        'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN'
      ).trigger('click');
      await flushPromises();

      await rowsOf(wrapper)[1]
        .find('[data-testid="whatsapp-group-also-in"]')
        .trigger('click');
      await wrapper
        .findAll('[data-testid="dialog-confirm"]')
        .find(button => button.text().includes('ELSEWHERE.DISABLE_ALL'))
        .trigger('click');
      await flushPromises();

      expect(rowsOf(wrapper)).toHaveLength(2);
      expect(switchOf(rowsOf(wrapper)[1]).attributes('aria-checked')).toBe(
        'false'
      );
    });

    it('shows the last page when the one asked for is past the end', async () => {
      const wrapper = await mountPage(undefined, { total: 30 });
      WhatsappGroupsAPI.inboxGroups
        .mockResolvedValueOnce(listOf([], { total: 20 }))
        .mockResolvedValueOnce(listOf(GROUPS, { total: 20 }));

      await wrapper.find('[data-testid="page-2"]').trigger('click');
      await flushPromises();

      expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenLastCalledWith(7, {
        page: 1,
        search: '',
        onlyShown: false,
      });
      expect(rowsOf(wrapper)).toHaveLength(4);
    });

    it('keeps the answer to the newest filter when an older one arrives later', async () => {
      const wrapper = await mountPage();
      let older;
      WhatsappGroupsAPI.inboxGroups
        .mockImplementationOnce(
          () =>
            new Promise(resolve => {
              older = resolve;
            })
        )
        .mockResolvedValueOnce(listOf([GROUPS[0]], { total: 1 }));

      await filterTab(
        wrapper,
        'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN'
      ).trigger('click');
      await filterTab(wrapper, 'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.ALL').trigger(
        'click'
      );
      await flushPromises();
      older(listOf([GROUPS[1], GROUPS[2]]));
      await flushPromises();

      expect(rowsOf(wrapper).map(row => row.text())).toEqual([
        expect.stringContaining('Off here'),
      ]);
    });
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

  describe('selecting groups and turning them on or off', () => {
    const bulkButton = (wrapper, shown) =>
      wrapper.find(
        `[data-testid="whatsapp-groups-bulk-${shown ? 'on' : 'off'}"]`
      );
    const bulkConfirm = wrapper =>
      wrapper
        .findAll('[data-testid="dialog-confirm"]')
        .find(button =>
          button.text().startsWith('INBOX_MGMT.WHATSAPP_GROUPS.BULK.CONFIRM')
        );
    const pageBox = wrapper =>
      wrapper.find('[data-testid="whatsapp-groups-select-page"] input');
    const rowBox = (wrapper, index) =>
      rowsOf(wrapper)[index].find(
        '[data-testid="whatsapp-group-select"] input'
      );
    const notice = wrapper =>
      wrapper.find('[data-testid="whatsapp-groups-select-notice"]');
    const operation = attributes => ({
      id: 'op-1',
      shown: false,
      status: 'running',
      total: 2,
      processed: 0,
      changed: 0,
      changed_contact_ids: [],
      failures: [],
      ...attributes,
    });
    const confirmBulk = async (wrapper, shown) => {
      await bulkButton(wrapper, shown).trigger('click');
      await flushPromises();
      await bulkConfirm(wrapper).trigger('click');
      await flushPromises();
    };

    afterEach(() => vi.useRealTimers());

    it('selects the page from the header, and offers the whole search once the page is selected', async () => {
      const wrapper = await mountPage(undefined, { total: 30 });

      expect(bulkButton(wrapper, true).exists()).toBe(false);
      await pageBox(wrapper).setValue(true);

      expect(
        rowsOf(wrapper).every(
          row =>
            row.find('[data-testid="whatsapp-group-select"] input').element
              .checked
        )
      ).toBe(true);
      expect(notice(wrapper).text()).toContain(
        'INBOX_MGMT.WHATSAPP_GROUPS.BULK.PAGE_SELECTED'
      );
      expect(bulkButton(wrapper, true).exists()).toBe(true);

      await notice(wrapper)
        .find('[data-testid="whatsapp-groups-select-all"]')
        .trigger('click');
      expect(notice(wrapper).text()).toContain(
        'INBOX_MGMT.WHATSAPP_GROUPS.BULK.ALL_SELECTED'
      );

      await notice(wrapper)
        .find('[data-testid="whatsapp-groups-clear-selection"]')
        .trigger('click');
      expect(notice(wrapper).exists()).toBe(false);
      expect(rowBox(wrapper, 0).element.checked).toBe(false);
    });

    it('names each checkbox for a screen reader', async () => {
      const wrapper = await mountPage();

      expect(
        wrapper.find('[data-testid="whatsapp-groups-select-page"]').text()
      ).toBe('INBOX_MGMT.WHATSAPP_GROUPS.BULK.SELECT_PAGE');
      expect(
        rowsOf(wrapper)[0].find('[data-testid="whatsapp-group-select"]').text()
      ).toBe('INBOX_MGMT.WHATSAPP_GROUPS.BULK.SELECT_ROW');
    });

    it('selects nothing while the rows on screen are not those of the page asked for', async () => {
      const wrapper = await mountPage(undefined, { total: 30 });
      WhatsappGroupsAPI.inboxGroups.mockRejectedValueOnce(new Error('boom'));

      await wrapper.find('[data-testid="page-2"]').trigger('click');
      await flushPromises();

      expect(
        wrapper
          .find('[data-testid="whatsapp-groups-pagination"]')
          .attributes('data-page')
      ).toBe('1');
      expect(pageBox(wrapper).element.disabled).toBe(false);

      let answer;
      WhatsappGroupsAPI.inboxGroups.mockImplementationOnce(
        () =>
          new Promise(resolve => {
            answer = resolve;
          })
      );
      await wrapper.find('[data-testid="page-2"]').trigger('click');
      expect(pageBox(wrapper).element.disabled).toBe(true);
      expect(rowBox(wrapper, 0).element.disabled).toBe(true);
      answer(listOf([GROUPS[0]], { total: 30 }));
      await flushPromises();
      expect(pageBox(wrapper).element.disabled).toBe(false);
    });

    it('acts on nothing while a search is still being typed', async () => {
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
      const wrapper = await mountPage();
      await rowBox(wrapper, 0).setValue(true);

      await wrapper
        .find('[data-testid="whatsapp-groups-search"] input')
        .setValue('on h');

      // The selection of the old search is gone, and nothing can be selected until the new one is read.
      expect(rowBox(wrapper, 0).element.checked).toBe(false);
      expect(rowBox(wrapper, 0).element.disabled).toBe(true);
      expect(bulkButton(wrapper, true).exists()).toBe(false);
    });

    it('keeps an older answer that lands after a search was typed as the older list', async () => {
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
      let first;
      WhatsappGroupsAPI.inboxGroups
        .mockImplementationOnce(
          () =>
            new Promise(resolve => {
              first = resolve;
            })
        )
        .mockRejectedValueOnce(new Error('boom'));
      WhatsappGroupsAPI.bulkStatus.mockResolvedValue({
        data: { payload: null },
      });
      const wrapper = mount(WhatsappGroupsPage, {
        props: { inbox: { id: 7 } },
        global: { stubs },
      });
      await flushPromises();

      await wrapper
        .find('[data-testid="whatsapp-groups-search"] input')
        .setValue('on h');
      first(listOf(GROUPS, { total: 30 }));
      await flushPromises();
      await vi.advanceTimersByTimeAsync(1000);
      await flushPromises();

      expect(rowsOf(wrapper)).toHaveLength(4);
      expect(pageBox(wrapper).element.disabled).toBe(true);
      expect(rowBox(wrapper, 0).element.disabled).toBe(true);
    });

    it('offers no whole search when the page holds all of it', async () => {
      const wrapper = await mountPage();

      await pageBox(wrapper).setValue(true);

      expect(notice(wrapper).exists()).toBe(false);
    });

    it('marks the header as partly selected when some rows are checked', async () => {
      const wrapper = await mountPage();

      await rowBox(wrapper, 1).setValue(true);

      expect(pageBox(wrapper).element.indeterminate).toBe(true);
      expect(
        wrapper.find('[data-testid="whatsapp-groups-selected-count"]').exists()
      ).toBe(true);
    });

    it('counts and turns off the groups checked by hand', async () => {
      vi.useFakeTimers();
      const wrapper = await mountPage();
      WhatsappGroupsAPI.bulkSetShown
        .mockResolvedValueOnce({ data: { count: 1 } })
        .mockResolvedValueOnce({ data: { payload: operation({ total: 1 }) } });

      await rowBox(wrapper, 0).setValue(true);
      await rowBox(wrapper, 1).setValue(true);
      await bulkButton(wrapper, false).trigger('click');
      await flushPromises();

      expect(WhatsappGroupsAPI.bulkSetShown).toHaveBeenLastCalledWith(7, {
        shown: false,
        contactIds: [1, 2],
        dryRun: true,
      });
      expect(wrapper.text()).toContain(
        'INBOX_MGMT.WHATSAPP_GROUPS.BULK.CONFIRM_OFF_DESCRIPTION'
      );

      await bulkConfirm(wrapper).trigger('click');
      await flushPromises();
      expect(WhatsappGroupsAPI.bulkSetShown).toHaveBeenLastCalledWith(7, {
        shown: false,
        contactIds: [1, 2],
      });
      expect(rowBox(wrapper, 0).element.checked).toBe(false);
    });

    it('sends the whole search, not a list of ids, when the whole search is selected', async () => {
      vi.useFakeTimers();
      const wrapper = await mountPage(undefined, { total: 30 });
      WhatsappGroupsAPI.inboxGroups.mockResolvedValue(
        listOf(GROUPS, { total: 30, shown_total: 30 })
      );
      await filterTab(
        wrapper,
        'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN'
      ).trigger('click');
      await searchFor(wrapper, 'here');
      WhatsappGroupsAPI.bulkSetShown
        .mockResolvedValueOnce({ data: { count: 30 } })
        .mockResolvedValueOnce({ data: { payload: operation({ total: 30 }) } });

      await pageBox(wrapper).setValue(true);
      await notice(wrapper)
        .find('[data-testid="whatsapp-groups-select-all"]')
        .trigger('click');
      await confirmBulk(wrapper, false);

      expect(WhatsappGroupsAPI.bulkSetShown).toHaveBeenNthCalledWith(1, 7, {
        shown: false,
        search: 'here',
        onlyShown: true,
        dryRun: true,
      });
      expect(WhatsappGroupsAPI.bulkSetShown).toHaveBeenNthCalledWith(2, 7, {
        shown: false,
        search: 'here',
        onlyShown: true,
      });
    });

    it('unchecking a row of a whole search keeps only the rest of the page', async () => {
      const wrapper = await mountPage(undefined, { total: 30 });

      await pageBox(wrapper).setValue(true);
      await notice(wrapper)
        .find('[data-testid="whatsapp-groups-select-all"]')
        .trigger('click');
      await rowBox(wrapper, 0).setValue(false);

      expect(notice(wrapper).exists()).toBe(false);
      expect(rowBox(wrapper, 0).element.checked).toBe(false);
      expect(rowBox(wrapper, 1).element.checked).toBe(true);
    });

    it('clears the selection on another page, search or filter', async () => {
      const wrapper = await mountPage(undefined, { total: 30 });

      await rowBox(wrapper, 0).setValue(true);
      await wrapper.find('[data-testid="page-2"]').trigger('click');
      await flushPromises();
      expect(rowBox(wrapper, 0).element.checked).toBe(false);

      await rowBox(wrapper, 0).setValue(true);
      await filterTab(
        wrapper,
        'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN'
      ).trigger('click');
      await flushPromises();
      expect(rowBox(wrapper, 0).element.checked).toBe(false);
    });

    it('runs nothing when no selected group would change', async () => {
      const wrapper = await mountPage();
      WhatsappGroupsAPI.bulkSetShown.mockResolvedValueOnce({
        data: { count: 0 },
      });

      await rowBox(wrapper, 1).setValue(true);
      await bulkButton(wrapper, true).trigger('click');
      await flushPromises();

      expect(useAlert).toHaveBeenCalledWith(
        'INBOX_MGMT.WHATSAPP_GROUPS.BULK.NOTHING_ON'
      );
      expect(WhatsappGroupsAPI.bulkSetShown).toHaveBeenCalledTimes(1);
    });

    it('drops a count asked for a selection that changed before it arrived', async () => {
      let answer;
      WhatsappGroupsAPI.bulkSetShown.mockImplementationOnce(
        () =>
          new Promise(resolve => {
            answer = resolve;
          })
      );
      const wrapper = await mountPage();

      await rowBox(wrapper, 0).setValue(true);
      await bulkButton(wrapper, true).trigger('click');
      await rowBox(wrapper, 1).setValue(true);
      answer({ data: { count: 1 } });
      await flushPromises();

      expect(wrapper.text()).not.toContain(
        'INBOX_MGMT.WHATSAPP_GROUPS.BULK.CONFIRM_ON_DESCRIPTION'
      );
    });

    it('switches the rows as the server changes them, keeps them in place, and reports the result with the failures by name', async () => {
      vi.useFakeTimers();
      const wrapper = await mountPage();
      WhatsappGroupsAPI.bulkSetShown
        .mockResolvedValueOnce({ data: { count: 2 } })
        .mockResolvedValueOnce({ data: { payload: operation() } });
      WhatsappGroupsAPI.bulkStatus
        .mockResolvedValueOnce({
          data: {
            payload: operation({
              processed: 1,
              changed: 1,
              changed_contact_ids: [2],
            }),
          },
        })
        .mockResolvedValueOnce({
          data: {
            payload: operation({
              status: 'done',
              processed: 2,
              changed: 1,
              changed_contact_ids: [2],
              failures: [{ contact_id: 3, name: 'On here and elsewhere' }],
            }),
          },
        });

      await rowBox(wrapper, 1).setValue(true);
      await rowBox(wrapper, 2).setValue(true);
      await confirmBulk(wrapper, false);

      expect(
        wrapper.find('[data-testid="whatsapp-groups-bulk-progress"]').exists()
      ).toBe(true);

      await rowBox(wrapper, 0).setValue(true);
      expect(bulkButton(wrapper, true).attributes('disabled')).toBeDefined();

      // The totals are read again while it changes groups, the rows staying as they are.
      WhatsappGroupsAPI.inboxGroups.mockResolvedValueOnce(
        listOf([], { shown_total: 2 })
      );
      await vi.advanceTimersByTimeAsync(1000);
      await flushPromises();
      expect(
        filterTab(wrapper, 'INBOX_MGMT.WHATSAPP_GROUPS.FILTER.SHOWN').text()
      ).toContain('(2)');
      expect(rowsOf(wrapper)).toHaveLength(4);
      expect(switchOf(rowsOf(wrapper)[1]).attributes('aria-checked')).toBe(
        'false'
      );
      expect(switchOf(rowsOf(wrapper)[2]).attributes('aria-checked')).toBe(
        'true'
      );

      await vi.advanceTimersByTimeAsync(1000);
      await flushPromises();
      expect(
        wrapper
          .find('[data-testid="whatsapp-groups-bulk-status"]')
          .attributes('data-status')
      ).toBe('done');
      expect(
        wrapper
          .find('[data-testid="whatsapp-groups-bulk-failure-names"]')
          .text()
      ).toContain('On here and elsewhere');
      expect(useAlert).toHaveBeenCalledWith(
        'INBOX_MGMT.WHATSAPP_GROUPS.BULK.DONE_OFF'
      );
      // The totals once while it ran, and the page and its totals again once it ended.
      expect(WhatsappGroupsAPI.inboxGroups).toHaveBeenCalledTimes(3);

      await vi.advanceTimersByTimeAsync(5000);
      expect(WhatsappGroupsAPI.bulkStatus).toHaveBeenCalledTimes(3);
    });

    it('unlocks the actions when the operation it follows is gone', async () => {
      vi.useFakeTimers();
      const wrapper = await mountPage();
      WhatsappGroupsAPI.bulkSetShown
        .mockResolvedValueOnce({ data: { count: 1 } })
        .mockResolvedValueOnce({ data: { payload: operation() } });
      WhatsappGroupsAPI.bulkStatus.mockResolvedValue({
        data: { payload: null },
      });

      await rowBox(wrapper, 0).setValue(true);
      await confirmBulk(wrapper, true);
      await vi.advanceTimersByTimeAsync(1000);
      await flushPromises();

      await rowBox(wrapper, 0).setValue(true);
      expect(bulkButton(wrapper, true).attributes('disabled')).toBeUndefined();
    });

    it('schedules nothing once the page is gone', async () => {
      vi.useFakeTimers();
      const wrapper = await mountPage();
      WhatsappGroupsAPI.bulkSetShown
        .mockResolvedValueOnce({ data: { count: 1 } })
        .mockResolvedValueOnce({ data: { payload: operation() } });

      await rowBox(wrapper, 0).setValue(true);
      await confirmBulk(wrapper, true);
      wrapper.unmount();
      await vi.advanceTimersByTimeAsync(5000);

      expect(WhatsappGroupsAPI.bulkStatus).toHaveBeenCalledTimes(1);
    });

    it('follows an action still running when the page opens again', async () => {
      vi.useFakeTimers();
      WhatsappGroupsAPI.bulkStatus.mockResolvedValue({
        data: { payload: operation({ changed: 1, changed_contact_ids: [2] }) },
      });
      const wrapper = await mountPage();
      await vi.advanceTimersByTimeAsync(0);
      await flushPromises();

      expect(
        wrapper.find('[data-testid="whatsapp-groups-bulk-progress"]').exists()
      ).toBe(true);
      expect(switchOf(rowsOf(wrapper)[1]).attributes('aria-checked')).toBe(
        'false'
      );
    });

    it('shows the result of an action it followed that ended while the page was closed, until it is dismissed', async () => {
      useMemoryStorage();
      vi.useFakeTimers();
      WhatsappGroupsAPI.bulkStatus.mockResolvedValue({
        data: { payload: operation({ changed: 1, changed_contact_ids: [2] }) },
      });
      const first = await mountPage();
      await vi.advanceTimersByTimeAsync(0);
      first.unmount();

      const done = operation({
        status: 'done',
        processed: 2,
        changed: 2,
        changed_contact_ids: [2, 3],
        failures: [{ contact_id: 4, name: 'Grupo Falho' }],
      });
      WhatsappGroupsAPI.bulkStatus.mockResolvedValue({
        data: { payload: done },
      });
      const back = await mountPage();
      await flushPromises();

      expect(
        back.find('[data-testid="whatsapp-groups-bulk-result"]').exists()
      ).toBe(true);
      expect(
        back.find('[data-testid="whatsapp-groups-bulk-failure-names"]').text()
      ).toBe('Grupo Falho');

      await back
        .find('[data-testid="whatsapp-groups-bulk-status"] button')
        .trigger('click');
      back.unmount();
      const later = await mountPage();
      await flushPromises();
      expect(
        later.find('[data-testid="whatsapp-groups-bulk-status"]').exists()
      ).toBe(false);
    });

    it('shows no finished action it did not follow', async () => {
      useMemoryStorage();
      WhatsappGroupsAPI.bulkStatus.mockResolvedValue({
        data: { payload: operation({ id: 'other', status: 'done' }) },
      });
      const wrapper = await mountPage();

      expect(
        wrapper.find('[data-testid="whatsapp-groups-bulk-status"]').exists()
      ).toBe(false);
    });

    it('is not offered to an agent', async () => {
      adminState.admin = false;
      const wrapper = await mountPage(undefined, { total: 30 });

      expect(
        wrapper.find('[data-testid="whatsapp-groups-selection"]').exists()
      ).toBe(false);
      expect(
        wrapper.find('[data-testid="whatsapp-group-select"]').exists()
      ).toBe(false);
      expect(WhatsappGroupsAPI.bulkStatus).not.toHaveBeenCalled();
    });

    it('follows the action that runs when another is refused, and enables the actions over a stalled one', async () => {
      vi.useFakeTimers();
      const wrapper = await mountPage();
      WhatsappGroupsAPI.bulkSetShown
        .mockResolvedValueOnce({ data: { count: 1 } })
        .mockRejectedValueOnce({ response: { status: 409 } });
      WhatsappGroupsAPI.bulkStatus.mockResolvedValue({
        data: { payload: operation({ id: 'op-2', stalled: true }) },
      });

      await rowBox(wrapper, 0).setValue(true);
      await confirmBulk(wrapper, true);
      await vi.advanceTimersByTimeAsync(0);
      await flushPromises();

      expect(useAlert).toHaveBeenCalledWith(
        'INBOX_MGMT.WHATSAPP_GROUPS.BULK.ALREADY_RUNNING'
      );
      expect(
        wrapper.find('[data-testid="whatsapp-groups-bulk-progress"]').text()
      ).toContain('INBOX_MGMT.WHATSAPP_GROUPS.BULK.STALLED');
      expect(bulkButton(wrapper, true).attributes('disabled')).toBeUndefined();
    });

    it('says nothing about a count that fails after the page is gone', async () => {
      let fail;
      WhatsappGroupsAPI.bulkSetShown.mockImplementationOnce(
        () =>
          new Promise((_, reject) => {
            fail = reject;
          })
      );
      const wrapper = await mountPage();

      await rowBox(wrapper, 0).setValue(true);
      await bulkButton(wrapper, true).trigger('click');
      wrapper.unmount();
      fail(new Error('boom'));
      await flushPromises();

      expect(useAlert).not.toHaveBeenCalled();
    });

    it('says nothing about a count that arrives after the page is gone', async () => {
      let answer;
      WhatsappGroupsAPI.bulkSetShown.mockImplementationOnce(
        () =>
          new Promise(resolve => {
            answer = resolve;
          })
      );
      const wrapper = await mountPage();

      await rowBox(wrapper, 0).setValue(true);
      await bulkButton(wrapper, true).trigger('click');
      wrapper.unmount();
      answer({ data: { count: 0 } });
      await flushPromises();

      expect(useAlert).not.toHaveBeenCalled();
    });
  });
});
