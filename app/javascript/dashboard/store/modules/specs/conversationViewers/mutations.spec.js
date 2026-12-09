import types from '../../../mutation-types';
import { mutations } from '../../conversationViewers';

describe('#mutations', () => {
  describe('#SET_CONVERSATION_VIEWERS', () => {
    it('stores viewers for a conversation', () => {
      const state = { records: {} };
      mutations[types.SET_CONVERSATION_VIEWERS](state, {
        conversationId: 12,
        users: [{ id: 1, name: 'Ada' }],
      });
      expect(state.records).toEqual({
        12: [{ id: 1, name: 'Ada' }],
      });
    });

    it('replaces the previous list', () => {
      const state = {
        records: { 12: [{ id: 1, name: 'Ada' }] },
      };
      mutations[types.SET_CONVERSATION_VIEWERS](state, {
        conversationId: 12,
        users: [{ id: 2, name: 'Grace' }],
      });
      expect(state.records).toEqual({
        12: [{ id: 2, name: 'Grace' }],
      });
    });
  });
});
