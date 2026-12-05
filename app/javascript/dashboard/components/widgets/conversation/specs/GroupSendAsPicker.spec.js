import { flushPromises, mount } from '@vue/test-utils';
import { createStore } from 'vuex';
import GroupSendAsPicker from '../GroupSendAsPicker.vue';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';
import { emitter } from 'shared/helpers/mitt';
import { BUS_EVENTS } from 'shared/constants/busEvents';

vi.mock('vue-i18n', async () => {
  const actual = await vi.importActual('vue-i18n');
  return {
    ...actual,
    useI18n: () => ({
      t: (key, params) => (params ? `${key}:${params.inboxName}` : key),
    }),
  };
});
vi.mock('dashboard/api/whatsappGroups', () => ({
  default: { groupInboxes: vi.fn() },
}));

const INBOXES = {
  1: { id: 1, name: 'Owner', provider_connection: { connection: 'open' } },
  2: { id: 2, name: 'Sales', provider_connection: { connection: 'open' } },
  3: { id: 3, name: 'Support', provider_connection: { connection: 'close' } },
};

const config = { baileysWhatsappGroupsEnabled: true };
const store = createStore({
  modules: {
    inboxes: {
      namespaced: true,
      getters: { getInbox: () => id => INBOXES[id] },
    },
    globalConfig: {
      namespaced: true,
      getters: { get: () => config },
    },
  },
});

const memberships = rows => ({ data: { payload: rows } });

let mounted = [];
const mountPicker = (props = {}) => {
  const wrapper = mount(GroupSendAsPicker, {
    props: { contactId: 7, ownerInboxId: 1, modelValue: null, ...props },
    global: { plugins: [store] },
  });
  mounted.push(wrapper);
  return wrapper;
};

describe('GroupSendAsPicker', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    config.baileysWhatsappGroupsEnabled = true;
  });
  // Every picker listens on the shared emitter until it unmounts.
  afterEach(() => {
    mounted.forEach(wrapper => wrapper.unmount());
    mounted = [];
  });

  it("lists every other member inbox after the conversation's own, with nothing set up, and an offline one cannot be picked", async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce(
      memberships([
        { inbox_id: 1, inbox_name: 'Owner', left: false, can_send_as: true },
        { inbox_id: 2, inbox_name: 'Sales', left: false, can_send_as: true },
        {
          inbox_id: 3,
          inbox_name: 'Support',
          left: false,
          can_send_as: true,
        },
        { inbox_id: 5, inbox_name: 'Gone', left: true, can_send_as: true },
        // A provider that does not send under the reserved id.
        {
          inbox_id: 6,
          inbox_name: 'Converted',
          left: false,
          can_send_as: false,
        },
      ])
    );

    const wrapper = mountPicker();
    await flushPromises();
    const options = wrapper.findAll('option');

    expect(options.map(option => option.text())).toEqual([
      'Owner',
      'Sales',
      'CONVERSATION.GROUP_SEND_AS.DISCONNECTED:Support',
    ]);
    expect(wrapper.find('select').element.value).toBe('');
    expect(options[2].attributes('disabled')).toBeDefined();
    expect(options[1].attributes('disabled')).toBeUndefined();
  });

  it('emits the picked inbox id, and null back on the owner', async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce(
      memberships([
        {
          inbox_id: 2,
          inbox_name: 'Sales',
          left: false,
          can_send_as: true,
        },
      ])
    );

    const wrapper = mountPicker();
    await flushPromises();
    await wrapper.find('select').setValue('2');
    await wrapper.find('select').setValue('');

    const updates = wrapper.emitted('update:modelValue').map(([v]) => v);
    expect(updates.slice(-2)).toEqual([2, null]);
  });

  // An agent with access to the conversation's inbox alone still sees which number replies.
  it("offers only the conversation's own inbox when no other one is available", async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce(
      memberships([
        { inbox_id: 1, inbox_name: 'Owner', left: false, can_send_as: true },
      ])
    );

    const wrapper = mountPicker();
    await flushPromises();

    expect(wrapper.findAll('option').map(option => option.text())).toEqual([
      'Owner',
    ]);
  });

  it('does not show while groups are off', async () => {
    config.baileysWhatsappGroupsEnabled = false;
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce(memberships([]));

    const wrapper = mountPicker();
    await flushPromises();

    expect(wrapper.find('[data-testid="group-send-as-picker"]').exists()).toBe(
      false
    );
  });

  // Set in the group panel of the open conversation, the composer is told.
  it('refreshes after a change in the same group, dropping a pick whose number left it', async () => {
    const sales = {
      inbox_id: 2,
      inbox_name: 'Sales',
      left: false,
      can_send_as: true,
    };
    WhatsappGroupsAPI.groupInboxes
      .mockResolvedValueOnce(memberships([sales]))
      .mockResolvedValueOnce(memberships([{ ...sales, left: true }]));

    const wrapper = mountPicker();
    await flushPromises();
    await wrapper.find('select').setValue('2');
    emitter.emit(BUS_EVENTS.GROUP_INBOX_ROLES_CHANGED, 99);
    await flushPromises();
    expect(WhatsappGroupsAPI.groupInboxes).toHaveBeenCalledTimes(1);

    emitter.emit(BUS_EVENTS.GROUP_INBOX_ROLES_CHANGED, 7);
    await flushPromises();

    expect(wrapper.findAll('option')).toHaveLength(1);
    expect(WhatsappGroupsAPI.groupInboxes).toHaveBeenCalledTimes(2);
    expect(wrapper.emitted('update:modelValue').at(-1)).toEqual([null]);
  });

  it('keeps the pick when a refresh fails', async () => {
    WhatsappGroupsAPI.groupInboxes
      .mockResolvedValueOnce(
        memberships([
          {
            inbox_id: 2,
            inbox_name: 'Sales',
            left: false,
            can_send_as: true,
          },
        ])
      )
      .mockRejectedValueOnce(new Error('offline'));

    const wrapper = mountPicker();
    await flushPromises();
    await wrapper.find('select').setValue('2');
    emitter.emit(BUS_EVENTS.GROUP_INBOX_ROLES_CHANGED, 7);
    await flushPromises();

    expect(wrapper.find('select').element.value).toBe('2');
    expect(wrapper.emitted('update:modelValue').at(-1)).toEqual([2]);
  });

  it('applies only the latest answer for the same group', async () => {
    let answerFirst;
    WhatsappGroupsAPI.groupInboxes
      .mockImplementationOnce(
        () =>
          new Promise(resolve => {
            answerFirst = resolve;
          })
      )
      .mockResolvedValueOnce(
        memberships([
          {
            inbox_id: 2,
            inbox_name: 'Sales',
            left: false,
            can_send_as: true,
          },
        ])
      );

    const wrapper = mountPicker();
    emitter.emit(BUS_EVENTS.GROUP_INBOX_ROLES_CHANGED, 7);
    await flushPromises();
    answerFirst(memberships([]));
    await flushPromises();

    expect(wrapper.text()).toContain('CONVERSATION.GROUP_SEND_AS.LABEL');
  });
});
