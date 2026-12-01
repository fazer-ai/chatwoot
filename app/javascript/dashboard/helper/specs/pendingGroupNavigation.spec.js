import { pendingGroupNavigation } from '../pendingGroupNavigation';

const JID = ['120363000000000077', 'g.us'].join('@');

describe('pendingGroupNavigation', () => {
  afterEach(() => {
    pendingGroupNavigation.consume();
    pendingGroupNavigation.forget();
  });

  // The join event or the roster sync can broadcast the thread before the create request answers.
  it('returns a conversation that arrived before the create response', () => {
    const conversations = [{ id: 5, meta: { sender: { identifier: JID } } }];

    expect(pendingGroupNavigation.findOrWait(JID, conversations)).toBe(5);
    expect(pendingGroupNavigation.consume()).toBeNull();
  });

  // A filtered list or another inbox's view keeps the announced thread out of the store.
  it('returns a conversation announced before the response that the list left out', () => {
    pendingGroupNavigation.remember(JID, 9);

    expect(pendingGroupNavigation.findOrWait(JID, [])).toBe(9);
  });

  it('waits for the conversation when it has not arrived yet', () => {
    expect(pendingGroupNavigation.findOrWait(JID, [])).toBeNull();
    expect(pendingGroupNavigation.consume()).toBe(JID);
  });
});
