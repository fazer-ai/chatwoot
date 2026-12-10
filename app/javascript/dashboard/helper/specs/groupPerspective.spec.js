import {
  chatInboxId,
  groupPerspective,
  panelInboxId,
  setGroupPerspective,
} from '../groupPerspective';

describe('chatInboxId', () => {
  it('[C19] reads an ordinary conversation from its own inbox', () => {
    expect(chatInboxId({ id: 1, inbox_id: 5, group_type: 'individual' })).toBe(
      5
    );
    expect(chatInboxId(null)).toBeNull();
  });

  it('[C19] reads a WhatsApp group from the number it is sent through, never the hidden inbox', () => {
    const chat = { id: 2, inbox_id: 99, group_type: 'group' };
    expect(chatInboxId(chat)).toBeNull();

    setGroupPerspective(2, 7);
    expect(groupPerspective(2)).toBe(7);
    expect(chatInboxId(chat)).toBe(7);
  });

  it("reads a group's replica from its own inbox, whatever number was picked elsewhere", () => {
    const replica = {
      id: 3,
      inbox_id: 12,
      group_type: 'group',
      group_replica: true,
    };
    setGroupPerspective(3, 7);
    expect(chatInboxId(replica)).toBe(12);
  });
});

describe('panelInboxId', () => {
  const inboxes = {
    7: { id: 7, capabilities: ['groups', 'echo_by_reserved_id'] },
    8: { id: 8, capabilities: ['groups', 'group_management', 'group_admin'] },
    9: { id: 9, capabilities: ['groups'] },
  };
  const inboxById = id => inboxes[id] || {};

  it('acts as the number the agent sends through', () => {
    const chat = {
      id: 30,
      inbox_id: 99,
      group_type: 'group',
      audience_inbox_ids: [99, 8],
    };
    setGroupPerspective(30, 7);
    expect(panelInboxId(chat, inboxById)).toBe(7);
  });

  it('acts as a number that manages the group when the agent has none to send through', () => {
    const chat = {
      id: 31,
      inbox_id: 99,
      group_type: 'group',
      audience_inbox_ids: [99, 9, 8],
    };
    expect(panelInboxId(chat, inboxById)).toBe(8);
  });

  it('acts as nothing when no number of the agent manages the group', () => {
    const chat = {
      id: 32,
      inbox_id: 99,
      group_type: 'group',
      audience_inbox_ids: [99, 9, 12],
    };
    expect(panelInboxId(chat, inboxById)).toBeNull();
  });

  it('reads an ordinary conversation from its own inbox', () => {
    expect(
      panelInboxId({ id: 33, inbox_id: 5, group_type: 'individual' }, inboxById)
    ).toBe(5);
  });
});
