import { flushPromises, mount } from '@vue/test-utils';
import { createStore } from 'vuex';
import GroupSendAsPicker from '../GroupSendAsPicker.vue';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';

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

const store = createStore({
  modules: {
    inboxes: {
      namespaced: true,
      getters: { getInbox: () => id => INBOXES[id] },
    },
  },
});

const memberships = rows => ({ data: { payload: rows } });

const mountPicker = (props = {}) =>
  mount(GroupSendAsPicker, {
    props: { contactId: 7, ownerInboxId: 1, modelValue: null, ...props },
    global: { plugins: [store] },
  });

describe('GroupSendAsPicker', () => {
  it('lists the reply inboxes after the owner, and an offline one cannot be picked', async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce(
      memberships([
        { inbox_id: 1, inbox_name: 'Owner', role: 'owner', left: false },
        { inbox_id: 2, inbox_name: 'Sales', role: 'reply', left: false },
        { inbox_id: 3, inbox_name: 'Support', role: 'reply', left: false },
        { inbox_id: 4, inbox_name: 'Hidden', role: 'hidden', left: false },
        { inbox_id: 5, inbox_name: 'Gone', role: 'reply', left: true },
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
    expect(options[2].attributes('disabled')).toBeDefined();
    expect(options[1].attributes('disabled')).toBeUndefined();
  });

  it('emits the picked inbox id, and null back on the owner', async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce(
      memberships([
        { inbox_id: 2, inbox_name: 'Sales', role: 'reply', left: false },
      ])
    );

    const wrapper = mountPicker();
    await flushPromises();
    await wrapper.find('select').setValue('2');
    await wrapper.find('select').setValue('');

    const updates = wrapper.emitted('update:modelValue').map(([v]) => v);
    expect(updates.slice(-2)).toEqual([2, null]);
  });

  it('does not show with no reply inbox', async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce(
      memberships([
        { inbox_id: 1, inbox_name: 'Owner', role: 'owner', left: false },
      ])
    );

    const wrapper = mountPicker();
    await flushPromises();

    expect(wrapper.find('[data-testid="group-send-as-picker"]').exists()).toBe(
      false
    );
  });
});
