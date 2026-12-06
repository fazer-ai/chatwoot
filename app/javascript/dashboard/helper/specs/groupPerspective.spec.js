import {
  chatInboxId,
  groupPerspective,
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
});
