import { flushPromises, shallowMount } from '@vue/test-utils';
import { createStore } from 'vuex';
import Banner from 'dashboard/components/ui/Banner.vue';
import ReplyBoxBanner from '../ReplyBoxBanner.vue';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
  useAssignmentError: vi.fn(),
}));

describe('ReplyBoxBanner', () => {
  const currentUser = { id: 7 };

  // The fork routes the claim through the `assignAgent` store action, which owns the optimistic
  // write and its rollback; the status only changes once that claim has gone through.
  it.each([false, true])(
    'only updates takeover after assignment succeeds (fails: %s)',
    async requestFails => {
      const assignAgent = vi.fn();
      const changeStatus = vi.fn();
      if (requestFails) {
        assignAgent.mockRejectedValue(new Error('Failed'));
      } else {
        assignAgent.mockResolvedValue();
      }
      const store = createStore({
        state: {
          chat: {
            id: 1,
            status: 'pending',
            meta: {
              assignee: { id: 3, name: 'Captain' },
              assignee_type: 'Captain::Assistant',
            },
          },
        },
        getters: {
          getSelectedChat: state => state.chat,
          getCurrentUser: () => currentUser,
        },
        actions: { assignAgent },
        mutations: { CHANGE_CONVERSATION_STATUS: changeStatus },
      });
      const wrapper = shallowMount(ReplyBoxBanner, {
        global: {
          plugins: [store],
          mocks: {
            $t: key => key,
          },
        },
      });

      const banner = wrapper.findComponent(Banner);
      expect(banner.exists()).toBe(true);
      banner.vm.$emit('primaryAction');
      await flushPromises();

      expect(assignAgent).toHaveBeenCalledWith(expect.anything(), {
        conversationId: 1,
        assignee: expect.objectContaining({ id: currentUser.id }),
        assigneeType: 'User',
      });
      if (requestFails) {
        expect(changeStatus).not.toHaveBeenCalled();
        expect(wrapper.findComponent(Banner).exists()).toBe(true);
        return;
      }
      expect(changeStatus).toHaveBeenCalledWith(expect.anything(), {
        conversationId: 1,
        status: 'open',
        snoozedUntil: null,
      });
    }
  );
});

// In a WhatsApp group's consolidated view the reply goes through the replica picked under "Send as",
// and so does the take-over a bot holding it asks for (#1158).
describe('ReplyBoxBanner with a replica picked under Send as', () => {
  const mountWith = ({ chat, sendingReplica, actions = {}, message = '' }) => {
    const store = createStore({
      state: { chat },
      getters: {
        getSelectedChat: state => state.chat,
        getCurrentUser: () => ({ id: 7 }),
      },
      actions: {
        assignAgent: vi.fn().mockResolvedValue(),
        fetchGroupReplicas: vi.fn().mockResolvedValue([]),
        ...actions,
      },
      mutations: { CHANGE_CONVERSATION_STATUS: vi.fn() },
    });
    return shallowMount(ReplyBoxBanner, {
      props: { sendingReplica, message },
      global: { plugins: [store], mocks: { $t: key => key } },
    });
  };
  const openedFree = { id: 1, status: 'open', meta: { assignee_type: null } };
  const openedHeld = {
    id: 1,
    status: 'pending',
    meta: { assignee: { id: 3, name: 'Robô' }, assignee_type: 'AgentBot' },
  };
  const pickedHeld = { id: 20, status: 'pending', assignee_type: 'AgentBot' };
  const pickedFree = { id: 20, status: 'open', assignee_type: 'User' };

  it('offers the take-over of the picked replica a bot holds, not of the opened one', () => {
    expect(
      mountWith({ chat: openedFree, sendingReplica: pickedHeld })
        .findComponent(Banner)
        .exists()
    ).toBe(true);
    expect(
      mountWith({ chat: openedHeld, sendingReplica: pickedFree })
        .findComponent(Banner)
        .exists()
    ).toBe(false);
  });

  it('assigns the picked replica and reads the replicas again', async () => {
    const assignAgent = vi.fn().mockResolvedValue();
    const fetchGroupReplicas = vi.fn().mockResolvedValue([]);
    const wrapper = mountWith({
      chat: openedFree,
      sendingReplica: pickedHeld,
      actions: { assignAgent, fetchGroupReplicas },
    });

    wrapper.findComponent(Banner).vm.$emit('primaryAction');
    await flushPromises();

    expect(assignAgent).toHaveBeenCalledWith(
      expect.anything(),
      expect.objectContaining({ conversationId: 20 })
    );
    expect(fetchGroupReplicas).toHaveBeenCalledWith(expect.anything(), 1);
  });

  it('asks to assign the picked replica, not the opened one a bot holds, once the agent types', async () => {
    const assignAgent = vi.fn().mockResolvedValue();
    const wrapper = mountWith({
      chat: openedHeld,
      sendingReplica: { ...pickedFree, assignee: null },
      actions: { assignAgent },
      message: 'oi',
    });

    const banner = wrapper.findComponent(Banner);
    expect(banner.props('bannerMessage')).toBe(
      'CONVERSATION.NOT_ASSIGNED_TO_YOU'
    );
    banner.vm.$emit('primaryAction');
    await flushPromises();

    expect(assignAgent).toHaveBeenCalledWith(
      expect.anything(),
      expect.objectContaining({ conversationId: 20 })
    );
  });

  it('asks nothing when the picked replica is already the agent own', () => {
    const wrapper = mountWith({
      chat: openedHeld,
      sendingReplica: { ...pickedFree, assignee: { id: 7, name: 'Eu' } },
      message: 'oi',
    });

    expect(wrapper.findComponent(Banner).exists()).toBe(false);
  });
});
