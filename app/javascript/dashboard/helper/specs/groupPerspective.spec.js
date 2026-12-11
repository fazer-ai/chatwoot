import { chatInboxId, panelInboxId } from '../groupPerspective';

describe('chatInboxId', () => {
  it('reads an ordinary conversation from its own inbox', () => {
    expect(chatInboxId({ id: 1, inbox_id: 5, group_type: 'individual' })).toBe(
      5
    );
    expect(chatInboxId(null)).toBeNull();
  });

  it("reads a group's replica from its own inbox", () => {
    const replica = {
      id: 3,
      inbox_id: 12,
      group_type: 'group',
      group_replica: true,
    };
    expect(chatInboxId(replica)).toBe(12);
  });

  it('reads any other group conversation from its own inbox too', () => {
    expect(chatInboxId({ id: 2, inbox_id: 9, group_type: 'group' })).toBe(9);
  });
});

describe('panelInboxId', () => {
  it("acts as the conversation's own inbox", () => {
    expect(
      panelInboxId({ id: 30, inbox_id: 7, group_type: 'group' }, () => ({}))
    ).toBe(7);
    expect(panelInboxId(null)).toBeNull();
  });
});
