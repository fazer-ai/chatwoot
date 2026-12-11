import {
  betterGroupRow,
  consolidateGroupReplicas,
  dedupeGroupMessages,
  groupReplicaTarget,
  reactionConversationId,
  reactionReplicaId,
  setGroupReplicaTarget,
} from '../groupConsolidation';

const replica = (id, extra = {}) => ({
  id,
  group_replica: true,
  meta: { sender: { id: 7 } },
  status: 'open',
  timestamp: 100,
  unread_count: 0,
  ...extra,
});

describe('consolidateGroupReplicas', () => {
  it('keeps conversations that are not replicas as they are', () => {
    const list = [{ id: 1 }, { id: 2 }];
    expect(consolidateGroupReplicas(list)).toEqual(list);
  });

  it('shows a group once, where its first replica stood', () => {
    const list = [
      replica(10, { timestamp: 300 }),
      { id: 2 },
      replica(11, { timestamp: 200 }),
    ];
    const result = consolidateGroupReplicas(list);
    expect(result.map(c => c.id)).toEqual([10, 2]);
    expect(result[0].group_consolidated_ids).toEqual([10, 11]);
    expect(result[0].timestamp).toBe(300);
  });

  it('takes the most active status among the replicas', () => {
    const list = [
      replica(10, { status: 'resolved' }),
      replica(11, { status: 'pending' }),
    ];
    expect(consolidateGroupReplicas(list)[0].status).toBe('pending');
  });

  it('counts each unseen group message once across replicas', () => {
    const list = [
      replica(10, { unread_count: 1, group_unread_keys: ['g3'] }),
      replica(11, { unread_count: 3, group_unread_keys: ['g3', 'g2', 'g1'] }),
    ];
    expect(consolidateGroupReplicas(list)[0].unread_count).toBe(3);
  });

  it('reads the replicas the server left out of the list from the entry snapshot', () => {
    const lead = replica(10, {
      unread_count: 1,
      group_entry: [
        { id: 10, status: 'open', last_activity_at: 100, unread_keys: ['g3'] },
        {
          id: 11,
          status: 'open',
          last_activity_at: 90,
          unread_keys: ['g3', 'g2'],
        },
      ],
    });
    const result = consolidateGroupReplicas([lead], new Set([10]));
    expect(result[0].unread_count).toBe(2);
    expect(result[0].group_consolidated_ids).toEqual([10, 11]);
  });

  it('ignores a snapshot replica the store holds outside this list', () => {
    const lead = replica(10, {
      group_entry: [
        { id: 10, status: 'open', unread_keys: [] },
        { id: 11, status: 'open', unread_keys: ['g1'] },
      ],
    });
    const result = consolidateGroupReplicas([lead], new Set([10, 11]));
    expect(result[0]).toBe(lead);
  });

  it('never counts fewer unread than a replica reports', () => {
    const list = [
      replica(10, { unread_count: 2, group_unread_keys: [] }),
      replica(11, { unread_count: 0 }),
    ];
    expect(consolidateGroupReplicas(list)[0].unread_count).toBe(2);
  });

  it('keeps groups apart', () => {
    const list = [
      replica(10),
      replica(20, { meta: { sender: { id: 8 } } }),
      replica(11),
    ];
    expect(consolidateGroupReplicas(list).map(c => c.id)).toEqual([10, 20]);
  });
});

describe('dedupeGroupMessages', () => {
  it("keeps the account's own row over echoes and other replicas' rows", () => {
    const echo = {
      id: 1,
      conversation_id: 10,
      group_content_key: 'g1',
      content_attributes: { account_author_inbox_id: 5 },
    };
    const sent = { id: 2, conversation_id: 11, group_content_key: 'g1' };
    const note = { id: 3, conversation_id: 11, private: true };
    expect(dedupeGroupMessages([echo, sent, note], 10)).toEqual([sent, note]);
  });

  it('prefers the open conversation row, then the oldest', () => {
    const other = { id: 1, conversation_id: 11, group_content_key: 'g1' };
    const own = { id: 2, conversation_id: 10, group_content_key: 'g1' };
    expect(betterGroupRow(own, other, 10)).toBe(true);
    expect(dedupeGroupMessages([other, own], 10)).toEqual([own]);
  });
});

describe('reactionConversationId', () => {
  const chat = { id: 10 };
  const replicas = [{ id: 10 }, { id: 20 }, { id: 30 }];

  afterEach(() => setGroupReplicaTarget(10, null));

  it('posts to the opened chat outside a consolidated view', () => {
    setGroupReplicaTarget(10, 20);

    expect(reactionConversationId(chat, { id: 1, conversation_id: 30 })).toBe(
      10
    );
  });

  it('goes through the replica picked under Send as, for a row of any replica', () => {
    setGroupReplicaTarget(10, 20);

    expect(
      reactionConversationId(chat, { id: 1, conversation_id: 30 }, replicas)
    ).toBe(20);
    expect(groupReplicaTarget(10)).toBe(20);
  });

  it('ignores a pick that is not one of the view replicas', () => {
    setGroupReplicaTarget(10, 99);

    expect(reactionReplicaId(chat, replicas)).toBe(10);
  });

  it("keeps a private note's reaction on the note's own replica", () => {
    setGroupReplicaTarget(10, 20);

    expect(
      reactionConversationId(
        chat,
        { id: 1, private: true, conversation_id: 30 },
        replicas
      )
    ).toBe(30);
  });

  it('forgets the pick when it is cleared', () => {
    setGroupReplicaTarget(10, 20);
    setGroupReplicaTarget(10, null);

    expect(groupReplicaTarget(10)).toBeNull();
    expect(
      reactionConversationId(chat, { id: 1, conversation_id: 30 }, replicas)
    ).toBe(10);
  });
});
