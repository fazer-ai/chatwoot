import { flushPromises, mount } from '@vue/test-utils';
import { createStore } from 'vuex';
import GroupSendAsPicker from '../GroupSendAsPicker.vue';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';
import { groupPerspective } from 'dashboard/helper/groupPerspective';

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

const row = (inboxId, name, extra = {}) => ({
  inbox_id: inboxId,
  inbox_name: name,
  shown: true,
  left: false,
  can_send_as: true,
  ...extra,
});
const memberships = rows => ({ data: { payload: rows } });

let mounted = [];
let conversationId = 100;
const mountPicker = (props = {}) => {
  conversationId += 1;
  const wrapper = mount(GroupSendAsPicker, {
    props: {
      contactId: 7,
      conversationId,
      ownerInboxId: 1,
      modelValue: null,
      ...props,
    },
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
  afterEach(() => {
    mounted.forEach(wrapper => wrapper.unmount());
    mounted = [];
  });

  it("lists the inboxes the group is on in after the conversation's own, and an offline one cannot be picked", async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce(
      memberships([
        row(2, 'Sales'),
        row(1, 'Owner'),
        row(3, 'Support'),
        row(4, 'Off here', { shown: false }),
        row(5, 'Gone', { left: true }),
        // A provider that does not send under the reserved id.
        row(6, 'Converted', { can_send_as: false }),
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
    expect(wrapper.find('select').element.value).toBe('1');
    expect(options[2].attributes('disabled')).toBeDefined();
    expect(options[1].attributes('disabled')).toBeUndefined();
  });

  it('emits the picked inbox id, and null back on the own inbox', async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce(
      memberships([row(1, 'Owner'), row(2, 'Sales')])
    );

    const wrapper = mountPicker();
    await flushPromises();
    await wrapper.find('select').setValue('2');
    await wrapper.find('select').setValue('1');

    const updates = wrapper.emitted('update:modelValue').map(([v]) => v);
    expect(updates.slice(-2)).toEqual([2, null]);
  });

  it('does not show with a single inbox to send through', async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce(
      memberships([row(1, 'Owner'), row(2, 'Sales', { shown: false })])
    );

    const wrapper = mountPicker();
    await flushPromises();

    expect(wrapper.find('[data-testid="group-send-as-picker"]').exists()).toBe(
      false
    );
  });

  it("sends through the agent's only inbox when the conversation's own is not one of theirs, with no picker", async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce(
      memberships([row(2, 'Sales')])
    );

    const wrapper = mountPicker();
    await flushPromises();

    expect(wrapper.find('[data-testid="group-send-as-picker"]').exists()).toBe(
      false
    );
    expect(wrapper.emitted('update:modelValue').at(-1)).toEqual([2]);
  });

  it('reads the numbers again when the inboxes the group is on in change', async () => {
    WhatsappGroupsAPI.groupInboxes
      .mockResolvedValueOnce(memberships([row(1, 'Owner')]))
      .mockResolvedValueOnce(memberships([row(1, 'Owner'), row(2, 'Sales')]));

    const wrapper = mountPicker({ audienceInboxIds: [1] });
    await flushPromises();
    expect(wrapper.find('[data-testid="group-send-as-picker"]').exists()).toBe(
      false
    );

    await wrapper.setProps({ audienceInboxIds: [1, 2] });
    await flushPromises();

    expect(wrapper.find('[data-testid="group-send-as-picker"]').exists()).toBe(
      true
    );
  });

  it('does not show while groups are off', async () => {
    config.baileysWhatsappGroupsEnabled = false;
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce(
      memberships([row(1, 'Owner'), row(2, 'Sales')])
    );

    const wrapper = mountPicker();
    await flushPromises();

    expect(wrapper.find('[data-testid="group-send-as-picker"]').exists()).toBe(
      false
    );
  });

  it('reads the thread from the picked number', async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce(
      memberships([row(1, 'Owner'), row(2, 'Sales')])
    );

    const wrapper = mountPicker();
    await flushPromises();
    const id = wrapper.props('conversationId');
    expect(groupPerspective(id)).toBe(1);

    await wrapper.find('select').setValue('2');
    await wrapper.setProps({ modelValue: 2 });
    expect(groupPerspective(id)).toBe(2);
  });

  it('applies only the latest answer when the group changes', async () => {
    let answerFirst;
    WhatsappGroupsAPI.groupInboxes
      .mockImplementationOnce(
        () =>
          new Promise(resolve => {
            answerFirst = resolve;
          })
      )
      .mockResolvedValueOnce(memberships([row(1, 'Owner'), row(2, 'Sales')]));

    const wrapper = mountPicker();
    await wrapper.setProps({ contactId: 8 });
    await flushPromises();
    answerFirst(memberships([]));
    await flushPromises();

    expect(wrapper.text()).toContain('CONVERSATION.GROUP_SEND_AS.LABEL');
  });
});
