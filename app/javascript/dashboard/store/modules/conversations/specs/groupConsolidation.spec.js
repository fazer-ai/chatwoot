import { groupMutations, routeGroupMessage } from '../groupConsolidation';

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
