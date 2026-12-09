import { getters } from '../../conversationViewers';

describe('#getters', () => {
  it('returns viewers for a conversation id', () => {
    const state = {
      records: { 7: [{ id: 1, name: 'Ada' }] },
    };
    expect(getters.getViewersByConversationId(state)(7)).toEqual([
      { id: 1, name: 'Ada' },
    ]);
  });

  it('returns an empty list when unknown', () => {
    const state = { records: {} };
    expect(getters.getViewersByConversationId(state)(99)).toEqual([]);
  });
});
