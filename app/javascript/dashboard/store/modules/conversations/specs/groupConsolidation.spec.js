import ConversationApi from 'dashboard/api/inbox/conversation';
import {
  groupActions,
  groupMutations,
  routeGroupMessage,
} from '../groupConsolidation';
import { mutations } from '..';
import actions from '../actions';
import MessageApi from '../../../../api/inbox/message';
import types from '../../../mutation-types';
import {
  filterDuplicateSourceMessages,
  getLastMessage,
} from 'dashboard/helper/conversationHelper';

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

  // The number open on screen could not read the message at first (#1216). `created_at` puts its row
  // before the author's (written on the phone) or after it (sent from the dashboard).
  describe.each([
    ['written on the phone', 5],
    ['sent from the dashboard', 1],
  ])('a message of another number %s, readable late', (_, sentAt) => {
    const authored = {
      id: 7,
      conversation_id: 11,
      source_id: 'M1',
      group_content_key: 'g1',
      content: 'olá',
      content_attributes: {},
      created_at: sentAt,
    };
    const unreadable = {
      id: 9,
      conversation_id: 10,
      source_id: 'M1',
      content: null,
      content_attributes: { account_author_inbox_id: 3, is_unsupported: true },
      created_at: 3,
    };
    const readable = {
      ...unreadable,
      group_content_key: 'g1',
      content: 'olá',
      content_attributes: { account_author_inbox_id: 3 },
    };
    const openWith = extra => {
      const open = chat(10, {
        consolidatedReplicaIds: [10, 11],
        messages: [authored, unreadable].sort(
          (a, b) => a.created_at - b.created_at
        ),
        ...extra,
      });
      return { open, state: { allConversations: [open], selectedChatId: 10 } };
    };

    it('leaves the author row alone on screen', () => {
      const { open, state } = openWith();

      mutations[types.ADD_MESSAGE](state, readable);

      const shown = filterDuplicateSourceMessages(open.messages);
      expect(open.messages.map(m => m.id)).toEqual([7]);
      expect(shown.map(m => m.content)).toEqual(['olá']);
    });

    it('shows its text in the preview of a list loaded before that', () => {
      const { open, state } = openWith({
        last_non_activity_message: unreadable,
      });

      mutations[types.ADD_MESSAGE](state, readable);

      expect(getLastMessage(open).content).toBe('olá');
    });

    it('leaves the preview on a later message', () => {
      const later = { id: 12, content: 'depois', created_at: 9 };
      const { open, state } = openWith({ last_non_activity_message: later });

      mutations[types.ADD_MESSAGE](state, readable);

      expect(getLastMessage(open).content).toBe('depois');
    });
  });

  // The row the list came with was still unreadable, and its readable copy leaves the timeline by
  // another way than its own late update (#1216). A reply sent from the dashboard is older than its
  // echo, so the preview reads the copy that came with the list.
  describe('the preview of a list loaded while the message was unreadable', () => {
    const authored = {
      id: 7,
      conversation_id: 11,
      group_content_key: 'g1',
      content: 'olá',
      content_attributes: {},
      created_at: 1,
    };
    const listed = {
      id: 9,
      conversation_id: 10,
      content: null,
      content_attributes: { is_unsupported: true },
      created_at: 3,
      in_reply_to_snippet: 'antes',
    };
    const readable = {
      id: 9,
      conversation_id: 10,
      group_content_key: 'g1',
      content: 'olá',
      content_attributes: { account_author_inbox_id: 3 },
      created_at: 3,
    };
    const openWith = messages => {
      const open = chat(10, {
        consolidatedReplicaIds: [10, 11],
        last_non_activity_message: listed,
        messages,
      });
      return { open, state: { allConversations: [open], selectedChatId: 10 } };
    };
    const expectPreview = open => {
      expect(open.messages.map(m => m.id)).toEqual([7]);
      expect(getLastMessage(open)).toMatchObject({
        content: 'olá',
        content_attributes: { account_author_inbox_id: 3 },
        in_reply_to_snippet: 'antes',
      });
    };

    it('shows the text when the group is opened after it arrived', () => {
      const { open, state } = openWith([authored, readable]);

      mutations.SET_GROUP_TIMELINE_LOADED(state, {
        id: 10,
        consolidated: true,
        page: [authored],
      });

      expectPreview(open);
    });

    it('shows the text when the reply is confirmed after the echo', () => {
      const pending = {
        ...authored,
        group_content_key: undefined,
        status: 'progress',
      };
      const { open, state } = openWith([pending, readable]);

      mutations[types.ADD_MESSAGE](state, authored);

      expectPreview(open);
    });

    it('shows the text when the row of the author comes after the echo', () => {
      const { open, state } = openWith([readable]);

      mutations[types.ADD_MESSAGE](state, authored);

      expectPreview(open);
    });

    it('shows the text when the timeline is thrown away to load again', () => {
      const { open, state } = openWith([readable]);

      mutations.RESET_GROUP_TIMELINE(state, 10);
      open.messages = [authored];

      expectPreview(open);
    });

    it('keeps the newer text when an older update arrives after it', () => {
      const { open, state } = openWith([authored]);
      open.last_non_activity_message = {
        ...readable,
        content: 'editada',
        updated_at: '2026-12-24T12:00:02.000Z',
      };

      mutations[types.ADD_MESSAGE](state, {
        ...readable,
        updated_at: '2026-12-24T12:00:01.000Z',
      });

      expect(getLastMessage(open).content).toBe('editada');
    });

    it('takes the text of a newer update', () => {
      const { open, state } = openWith([authored]);
      open.last_non_activity_message = {
        ...listed,
        updated_at: '2026-12-24T12:00:01.000Z',
      };

      mutations[types.ADD_MESSAGE](state, {
        ...readable,
        updated_at: '2026-12-24T12:00:02.000Z',
      });

      expectPreview(open);
    });

    it('shows the text when it arrives with the group open', () => {
      const { open, state } = openWith([authored, listed]);

      mutations[types.ADD_MESSAGE](state, readable);

      expectPreview(open);
    });
  });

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
          ai_assignee: { id: 3, name: 'Robô' },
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
      ai_assignee: null,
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
      ai_assignee: { id: 3, name: 'Robô' },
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

// Opening the group loads the server's page over the row the conversation list seeded the chat with,
// the opened replica's last message (#1196).
describe('the order of a consolidated timeline as its pages load', () => {
  const row = (id, createdAt, conversationId = 10, extra = {}) => ({
    id,
    conversation_id: conversationId,
    created_at: createdAt,
    ...extra,
  });
  const load = async (
    held,
    page,
    { currentInbox = null, after, ...extra } = {}
  ) => {
    const open = chat(10, {
      group_replica: true,
      messages: [...held],
      ...extra,
    });
    const state = { allConversations: [open], currentInbox };
    const commit = (type, payload) => mutations[type]?.(state, payload);
    vi.spyOn(MessageApi, 'getPreviousMessages').mockResolvedValue({
      data: { meta: {}, payload: page },
    });
    await actions.fetchPreviousMessages(
      { commit, dispatch: vi.fn(), state },
      { conversationId: 10, after }
    );
    return open.messages.map(message => message.id);
  };

  it("files another replica's newer note after the row the list seeded", async () => {
    const seed = row(3, 300);
    const page = [row(1, 100), seed, row(4, 400, 11, { private: true })];
    expect(await load([seed], page)).toEqual([1, 3, 4]);
  });

  it("keeps the server's order inside one second", async () => {
    const seed = row(9, 100);
    const page = [row(1, 50), seed, row(8, 100, 11)];
    expect(await load([seed], page)).toEqual([1, 9, 8]);
  });

  it('keeps a row that arrived while the page was on its way at its time', async () => {
    const live = row(5, 400);
    const page = [row(1, 100), row(4, 400, 11)];
    expect(await load([row(1, 100), live], page)).toEqual([1, 4, 5]);
  });

  // The first row is the cursor older pages are read from: with the seed there, the rows between it
  // and the page would never be asked for.
  it('leaves a seed older than the first page to the paging back', async () => {
    const page = Array.from({ length: 20 }, (_, i) =>
      row(100 + i, 1000 + i, 11)
    );
    expect(await load([row(3, 300)], page)).toEqual(page.map(({ id }) => id));
  });

  // The page after a message opened by its link starts past that message, so the seed is its only row.
  it('keeps the seed when it is the message the chat was opened at', async () => {
    const page = [row(4, 400, 11), row(5, 500, 11)];
    expect(await load([row(3, 300)], page, { after: '3' })).toEqual([3, 4, 5]);
    expect(await load([row(3, 300)], page, { after: '2' })).toEqual([4, 5]);
  });

  // That page comes in the order the rows were written, where imported history is newer than its time.
  it('keeps every row of a page that starts with a newer one', async () => {
    const page = [row(4, 400, 11), row(5, 350, 11)];
    expect(await load([row(3, 300)], page, { after: '3' })).toEqual([3, 5, 4]);
    expect(await load([row(2, 370)], page, { after: '3' })).toEqual([5, 2, 4]);
  });

  it('keeps the seed when the page comes empty', async () => {
    expect(await load([row(3, 300)], [], { after: '9' })).toEqual([3]);
  });

  it('keeps what is loaded when an older or a later page comes in', async () => {
    const held = [row(3, 300), row(4, 400, 11)];
    expect(
      await load(held, [row(1, 100, 11), row(2, 200)], { dataFetched: true })
    ).toEqual([1, 2, 3, 4]);
    expect(await load(held, [row(5, 500, 11)], { dataFetched: true })).toEqual([
      3, 4, 5,
    ]);
  });

  it('shows once a group message the seed holds another row of', async () => {
    const echo = row(3, 300, 10, {
      group_content_key: 'g1',
      content_attributes: { account_author_inbox_id: 2 },
    });
    const page = [row(2, 299, 11, { group_content_key: 'g1' }), row(4, 400)];
    expect(await load([echo], page)).toEqual([2, 4]);
  });

  it('leaves a plain timeline as the page and the held rows came', async () => {
    const page = [row(1, 100), row(4, 400)];
    expect(await load([row(3, 300)], page, { currentInbox: 1 })).toEqual([
      1, 4, 3,
    ]);
  });
});
