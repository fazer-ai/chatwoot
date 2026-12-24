import { flushPromises, mount } from '@vue/test-utils';
import { createStore } from 'vuex';
import ConversationApi from 'dashboard/api/inbox/conversation';
import { useAlert } from 'dashboard/composables';
import GroupReplicasPanel from '../GroupReplicasPanel.vue';

vi.mock('vue-i18n', () => ({ useI18n: () => ({ t: key => key }) }));
vi.mock('vue-router', () => ({
  useRoute: () => ({ params: { accountId: 1 } }),
}));
vi.mock('dashboard/composables', () => ({ useAlert: vi.fn() }));
vi.mock('dashboard/api/inbox/conversation', () => ({
  default: { show: vi.fn(), toggleStatus: vi.fn(), assignAgent: vi.fn() },
}));

const REASON = { attributeKey: 'reason', attributeDisplayType: 'text' };
const PLAN = { attributeKey: 'plan', attributeDisplayType: 'text' };

const replica = overrides => ({
  id: 20,
  inbox_id: 2,
  inbox_name: 'Sales',
  status: 'open',
  assignee: null,
  assignee_type: null,
  ai_assignee: null,
  reply_open: true,
  group_reply_reason: null,
  ...overrides,
});

const openModal = vi.fn();
const updateCustomAttributes = vi.fn();
let wrapper;

const mountPanel = async (sibling = {}, { required = [] } = {}) => {
  const chat = {
    id: 10,
    custom_attributes: {},
    consolidatedReplicas: [
      replica({ id: 10, inbox_id: 1, inbox_name: 'Support' }),
      replica(sibling),
    ],
  };
  const store = createStore({
    getters: {
      getCurrentAccountId: () => 1,
      'inboxAssignableAgents/getAssignableAgents': () => () => [
        { id: 9, name: 'Ana' },
      ],
      'accounts/getAccount': () => () => ({
        settings: { conversation_required_attributes: required },
      }),
      'accounts/isFeatureEnabledonAccount': () => () => true,
      'attributes/getConversationAttributes': () => [REASON, PLAN],
    },
    actions: {
      fetchGroupReplicas: vi.fn(),
      'inboxAssignableAgents/fetch': vi.fn(),
      updateCustomAttributes,
    },
  });
  wrapper = mount(GroupReplicasPanel, {
    props: { chat },
    global: {
      plugins: [store],
      stubs: {
        TeleportWithDirection: { template: '<div><slot /></div>' },
        RouterLink: { template: '<a><slot /></a>' },
        ConversationResolveAttributesModal: {
          name: 'ConversationResolveAttributesModal',
          emits: ['submit'],
          methods: { open: openModal },
          template: '<div />',
        },
      },
    },
  });
  await wrapper
    .find('[data-test-id="group-replicas-panel-toggle"]')
    .trigger('click');
};

const clickToggle = async () => {
  await wrapper
    .find('[data-test-id="group-replica-toggle-2"]')
    .trigger('click');
  await flushPromises();
};

describe('GroupReplicasPanel', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    ConversationApi.toggleStatus.mockResolvedValue({});
    ConversationApi.assignAgent.mockResolvedValue({});
    updateCustomAttributes.mockResolvedValue();
  });
  afterEach(() => wrapper.unmount());

  describe('resolving a replica', () => {
    const required = ['reason', 'plan'];

    it('asks for the required attributes that replica is missing, and resolves nothing yet', async () => {
      ConversationApi.show.mockResolvedValue({
        data: { custom_attributes: { plan: 'gold' } },
      });
      await mountPanel({}, { required });
      await clickToggle();

      expect(ConversationApi.show).toHaveBeenCalledWith(20);
      const [missing, current] = openModal.mock.calls[0];
      expect(missing.map(attribute => attribute.value)).toEqual(['reason']);
      expect(current).toEqual({ plan: 'gold' });
      expect(ConversationApi.toggleStatus).not.toHaveBeenCalled();
    });

    it('merges what was filled in into that replica, then resolves it', async () => {
      ConversationApi.show.mockResolvedValue({
        data: { custom_attributes: { plan: 'gold' } },
      });
      await mountPanel({}, { required });
      await clickToggle();
      wrapper
        .findComponent({ name: 'ConversationResolveAttributesModal' })
        .vm.$emit('submit', {
          attributes: { reason: 'refund' },
          context: openModal.mock.calls[0][2],
        });
      await flushPromises();

      expect(updateCustomAttributes.mock.calls[0][1]).toEqual({
        conversationId: 20,
        customAttributes: { reason: 'refund' },
        merge: true,
      });
      expect(ConversationApi.toggleStatus).toHaveBeenCalledWith({
        conversationId: 20,
        status: 'resolved',
      });
    });

    it('stays open when the attributes could not be saved', async () => {
      ConversationApi.show.mockResolvedValue({ data: {} });
      updateCustomAttributes.mockRejectedValue(new Error('500'));
      await mountPanel({}, { required });
      await clickToggle();
      wrapper
        .findComponent({ name: 'ConversationResolveAttributesModal' })
        .vm.$emit('submit', {
          attributes: { reason: 'refund', plan: 'gold' },
          context: openModal.mock.calls[0][2],
        });
      await flushPromises();

      expect(ConversationApi.toggleStatus).not.toHaveBeenCalled();
      expect(useAlert).toHaveBeenCalled();
    });

    it('resolves at once when that replica has them all', async () => {
      ConversationApi.show.mockResolvedValue({
        data: { custom_attributes: { plan: 'gold', reason: 'refund' } },
      });
      await mountPanel({}, { required });
      await clickToggle();

      expect(openModal).not.toHaveBeenCalled();
      expect(ConversationApi.toggleStatus).toHaveBeenCalledWith({
        conversationId: 20,
        status: 'resolved',
      });
    });

    it('resolves nothing when its attributes cannot be read', async () => {
      ConversationApi.show.mockRejectedValue(new Error('500'));
      await mountPanel({}, { required });
      await clickToggle();

      expect(openModal).not.toHaveBeenCalled();
      expect(ConversationApi.toggleStatus).not.toHaveBeenCalled();
      expect(useAlert).toHaveBeenCalled();
    });

    it('asks nothing in the conversation the person moved to meanwhile', async () => {
      let answer;
      ConversationApi.show.mockReturnValue(
        new Promise(resolve => {
          answer = resolve;
        })
      );
      await mountPanel({}, { required });
      await clickToggle();
      await wrapper.setProps({
        chat: { ...wrapper.props('chat'), id: 11 },
      });
      answer({ data: {} });
      await flushPromises();

      expect(openModal).not.toHaveBeenCalled();
      expect(ConversationApi.toggleStatus).not.toHaveBeenCalled();
    });

    it('reopens without asking for them', async () => {
      await mountPanel({ status: 'resolved' }, { required });
      await clickToggle();

      expect(ConversationApi.show).not.toHaveBeenCalled();
      expect(ConversationApi.toggleStatus).toHaveBeenCalledWith({
        conversationId: 20,
        status: 'open',
      });
    });

    it('reads nothing first when the account requires no attribute', async () => {
      await mountPanel();
      await clickToggle();

      expect(ConversationApi.show).not.toHaveBeenCalled();
      expect(ConversationApi.toggleStatus).toHaveBeenCalledWith({
        conversationId: 20,
        status: 'resolved',
      });
    });
  });

  describe('who answers a replica', () => {
    const picker = () =>
      wrapper.find('[data-test-id="group-replica-assignee-2"] select');
    const shown = () => picker().element.selectedOptions[0].textContent.trim();
    const held = {
      status: 'pending',
      assignee_type: 'AgentBot',
      ai_assignee: { id: 9, name: 'Sales bot' },
    };

    it('names the bot holding it', async () => {
      await mountPanel(held);

      expect(shown()).toBe('Sales bot');
    });

    // The bot and the agent share the id 9: the bot's never stands for the agent's.
    it.each([
      ['an agent', '9', 9],
      ['nobody', '', null],
    ])('hands it from the bot to %s', async (_, value, agentId) => {
      await mountPanel(held);
      await picker().setValue(value);
      await flushPromises();

      expect(ConversationApi.assignAgent).toHaveBeenCalledWith({
        conversationId: 20,
        agentId,
      });
    });

    it('says a replica nobody holds is unassigned, with no bot to pick', async () => {
      await mountPanel();

      expect(shown()).toBe('CONVERSATION.GROUP_REPLICAS.UNASSIGNED');
      expect(picker().findAll('option')).toHaveLength(2);
    });
  });

  it.each([
    ['number_left', 'NUMBER_LEFT'],
    ['group_off', 'GROUP_OFF'],
    ['unsupported', 'UNSUPPORTED'],
    [null, 'REPLY_CLOSED'],
  ])('says why a replica is closed (%s)', async (reason, key) => {
    await mountPanel({ reply_open: false, group_reply_reason: reason });

    expect(wrapper.find('[data-test-id="group-replica-closed-2"]').text()).toBe(
      `CONVERSATION.GROUP_REPLICAS.${key}`
    );
    expect(
      wrapper.find('[data-test-id="group-replica-closed-1"]').exists()
    ).toBe(false);
  });
});
