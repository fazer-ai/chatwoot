import ConversationApi from 'dashboard/api/inbox/conversation';
import {
  groupActions,
  groupMutations,
  routeGroupMessage,
} from '../groupConsolidation';
import { mutations } from '..';
import types from '../../../mutation-types';

vi.mock('dashboard/api/inbox/conversation', () => ({
  default: { getConsolidatedGroupReplicas: vi.fn() },
}));

const chat = (id, extra = {}) => ({ id, messages: [], ...extra });

describe('routeGroupMessage', () => {
  it("updates the replica's unread rows and the snapshot of the entries carrying it", () => {
    const lead = chat(10, {
      group_entry: [{ id: 11, unread_keys: [], last_activity_at: 1 }],
    });
    const sibling = chat(11);
    const state = { allConversations: [lead, sibling], selectedChatId: null };
    const message = {
      id: 5,
      conversation_id: 11,
      conversation: { group_unread_keys: ['g9'], last_activity_at: 50 },
    };

    expect(routeGroupMessage(state, message)).toBe(false);
    expect(sibling.group_unread_keys).toEqual(['g9']);
    expect(lead.group_entry[0]).toMatchObject({
      unread_keys: ['g9'],
      last_activity_at: 50,
    });
  });

  it('puts a sibling row in the open consolidated timeline once per group message', () => {
    const open = chat(10, {
      consolidatedReplicaIds: [10, 11],
      messages: [{ id: 1, conversation_id: 10, created_at: 1 }],
    });
    const state = { allConversations: [open], selectedChatId: 10 };
    const row = {
      id: 7,
      conversation_id: 11,
      created_at: 2,
      group_content_key: 'g1',
    };

    routeGroupMessage(state, row);
    routeGroupMessage(state, { ...row, id: 8 });

    expect(open.messages.map(m => m.id)).toEqual([1, 7]);
  });

  it("drops the open replica's echo when the timeline already shows the account's row", () => {
    const open = chat(10, {
      consolidatedReplicaIds: [10, 11],
      messages: [{ id: 7, conversation_id: 11, group_content_key: 'g1' }],
    });
    const state = { allConversations: [open], selectedChatId: 10 };
    const echo = {
      id: 9,
      conversation_id: 10,
      group_content_key: 'g1',
      content_attributes: { account_author_inbox_id: 3 },
    };

    expect(routeGroupMessage(state, echo)).toBe(true);
  });

  it.each([
    ['the replica that answered', 11],
    ['the replica that heard the echo', 10],
  ])(
    'joins a reply and its echo into one row when the reply is confirmed, seen from %s',
    (_, openId) => {
      const reply = { id: 7, conversation_id: 11, content_attributes: {} };
      const echo = {
        id: 9,
        conversation_id: 10,
        group_content_key: 'g1',
        content_attributes: { account_author_inbox_id: 3 },
      };
      const open = chat(openId, {
        consolidatedReplicaIds: [10, 11],
        messages: [reply, echo],
      });
      const state = { allConversations: [open], selectedChatId: openId };

      mutations[types.ADD_MESSAGE](state, {
        ...reply,
        updated_at: '2026-12-24T00:00:00Z',
        group_content_key: 'g1',
      });

      expect(open.messages.map(m => m.id)).toEqual([7]);
    }
  );

  it('leaves conversations that are not consolidated alone', () => {
    const open = chat(10);
    const state = { allConversations: [open], selectedChatId: 10 };
    expect(routeGroupMessage(state, { id: 1, conversation_id: 11 })).toBe(
      false
    );
    expect(open.messages).toEqual([]);
  });
});

describe('groupMutations', () => {
  it('clears the unread state of the replicas seen', () => {
    const lead = chat(10, {
      unread_count: 2,
      group_unread_keys: ['g1'],
      group_entry: [{ id: 11, unread_keys: ['g1'] }],
    });
    const state = { allConversations: [lead] };

    groupMutations.SET_GROUP_REPLICAS_SEEN(state, { ids: [10, 11] });

    expect(lead.unread_count).toBe(0);
    expect(lead.group_unread_keys).toEqual([]);
    expect(lead.group_entry[0].unread_keys).toEqual([]);
  });
});

describe('fetchGroupReplicas', () => {
  const run = async (held, answered) => {
    const open = chat(10, {
      consolidatedReplicaIds: held,
      dataFetched: true,
      messagesConsolidated: true,
      messages: [{ id: 1, conversation_id: 11, private: true }],
    });
    const state = { allConversations: [open] };
    const commit = vi.fn((type, payload) => {
      if (type === 'SET_GROUP_CONSOLIDATION')
        groupMutations.SET_GROUP_CONSOLIDATION(state, payload);
      if (type === 'RESET_GROUP_TIMELINE')
        groupMutations.RESET_GROUP_TIMELINE(state, payload);
    });
    const dispatch = vi.fn();
    ConversationApi.getConsolidatedGroupReplicas.mockResolvedValue({
      data: { replicas: answered.map(id => ({ id })) },
    });
    await groupActions.fetchGroupReplicas({ commit, dispatch, state }, 10);
    return { open, dispatch };
  };

  it("drops a replica's rows and reloads when the person no longer sees it", async () => {
    const { open, dispatch } = await run([10, 11], [10, 12]);
    expect(open.messages).toEqual([]);
    expect(dispatch).toHaveBeenCalledWith('fetchPreviousMessages', {
      conversationId: 10,
    });
  });

  it('keeps the timeline when the replicas seen are the same', async () => {
    const { open, dispatch } = await run([10, 11], [11, 10]);
    expect(open.messages).toHaveLength(1);
    expect(dispatch).not.toHaveBeenCalled();
  });
});

describe('routeGroupMessage paging boundary', () => {
  it("keeps a sibling's older row out until the timeline is loaded back to it", () => {
    const open = chat(10, {
      consolidatedReplicaIds: [10, 11],
      dataFetched: true,
      allMessagesLoaded: false,
      messages: Array.from({ length: 20 }, (_, i) => ({
        id: 100 + i,
        conversation_id: 10,
        created_at: 1000 + i,
      })),
    });
    const state = { allConversations: [open], selectedChatId: 10 };

    routeGroupMessage(state, { id: 500, conversation_id: 11, created_at: 5 });

    expect(open.messages[0].id).toBe(100);
    expect(open.messages).toHaveLength(20);
  });
});

describe('routeGroupMessage on a consolidated chat not on screen', () => {
  it('marks its timeline stale so opening it loads again', () => {
    const cached = chat(10, {
      consolidatedReplicaIds: [10, 11],
      messagesConsolidated: true,
      dataFetched: true,
    });
    const state = { allConversations: [cached], selectedChatId: 99 };

    routeGroupMessage(state, { id: 7, conversation_id: 11, private: true });

    expect(cached.groupTimelineStale).toBe(true);
    groupMutations.RESET_GROUP_TIMELINE(state, 10);
    expect(cached.groupTimelineStale).toBe(false);
  });
});

describe('routeGroupMessage when the replicas panel did not load', () => {
  // The timeline shows a note of replica 11 and the agent answers it there (#1135).
  const openWithNoteOf11 = () =>
    chat(10, {
      group_replica: true,
      messages: [
        { id: 1, conversation_id: 10, created_at: 1 },
        { id: 2, conversation_id: 11, created_at: 2, private: true },
      ],
    });

  it('keeps the answer, pending or failed, of a replica the timeline shows', () => {
    const open = openWithNoteOf11();
    const state = {
      allConversations: [open],
      selectedChatId: 10,
      currentInbox: null,
    };
    const failed = {
      id: 'pending-1',
      echo_id: 'pending-1',
      conversation_id: 11,
      created_at: 3,
      private: true,
      status: 'failed',
    };

    routeGroupMessage(state, failed);

    expect(open.messages.map(message => message.id)).toContain('pending-1');
  });

  it('ignores a replica the timeline does not show', () => {
    const open = openWithNoteOf11();
    const state = {
      allConversations: [open],
      selectedChatId: 10,
      currentInbox: null,
    };

    routeGroupMessage(state, { id: 9, conversation_id: 12, created_at: 3 });

    expect(open.messages.map(message => message.id)).toEqual([1, 2]);
  });
});

// The replicas panel is read when it opens. An event about a picked replica's conversation keeps who
// holds it and its status current, which the bot lock and the take-over banner read (#1158).
describe('a replica changing hands while the consolidated view is open', () => {
  const opened = () =>
    chat(1, {
      consolidatedReplicas: [
        { id: 1, status: 'open', assignee_type: null, assignee: null },
        {
          id: 20,
          status: 'pending',
          assignee_type: 'AgentBot',
          assignee: null,
        },
      ],
    });

  it('takes the new holder and status of the replica from the conversation event', () => {
    const state = { allConversations: [opened()], selectedChatId: 1 };

    mutations[types.UPDATE_CONVERSATION](state, {
      id: 20,
      status: 'open',
      updated_at: 200,
      meta: { assignee_type: 'User', assignee: { id: 9, name: 'Outra' } },
    });

    expect(state.allConversations[0].consolidatedReplicas[1]).toMatchObject({
      status: 'open',
      assignee_type: 'User',
      assignee: { id: 9, name: 'Outra' },
    });
  });

  it('locks again when a bot takes the replica back', () => {
    const state = { allConversations: [opened()], selectedChatId: 1 };
    state.allConversations[0].consolidatedReplicas[1] = {
      id: 20,
      status: 'open',
      assignee_type: 'User',
      assignee: { id: 9, name: 'Outra' },
      updated_at: 200,
    };

    mutations[types.UPDATE_CONVERSATION](state, {
      id: 20,
      status: 'pending',
      updated_at: 300,
      meta: { assignee_type: 'AgentBot', assignee: { id: 3, name: 'Robô' } },
    });

    expect(state.allConversations[0].consolidatedReplicas[1]).toMatchObject({
      status: 'pending',
      assignee_type: 'AgentBot',
      assignee: null,
    });
  });

  it('ignores an event older than what it holds, as the conversation itself does', () => {
    const state = { allConversations: [opened()], selectedChatId: 1 };
    mutations[types.UPDATE_CONVERSATION](state, {
      id: 20,
      status: 'open',
      updated_at: 300,
      meta: { assignee_type: 'User', assignee: { id: 9, name: 'Outra' } },
    });

    mutations[types.UPDATE_CONVERSATION](state, {
      id: 20,
      status: 'pending',
      updated_at: 250,
      meta: { assignee_type: 'AgentBot', assignee: { id: 3, name: 'Robô' } },
    });

    expect(state.allConversations[0].consolidatedReplicas[1]).toMatchObject({
      status: 'open',
      assignee_type: 'User',
      updated_at: 300,
    });
  });
});
