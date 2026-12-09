import types from '../mutation-types';
import ConversationAPI from '../../api/inbox/conversation';

const HEARTBEAT_MS = 20000;

const state = {
  records: {},
};

export const getters = {
  getViewersByConversationId: $state => conversationId => {
    return $state.records[Number(conversationId)] || [];
  },
};

export const actions = {
  set: ({ commit }, { conversationId, users }) => {
    commit(types.SET_CONVERSATION_VIEWERS, { conversationId, users });
  },

  clear: ({ commit }, { conversationId }) => {
    commit(types.SET_CONVERSATION_VIEWERS, { conversationId, users: [] });
  },

  updatePresence: async ({ commit }, { conversationId, status }) => {
    try {
      const { data } = await ConversationAPI.updateViewerPresence({
        conversationId,
        status,
      });
      commit(types.SET_CONVERSATION_VIEWERS, {
        conversationId,
        users: data.users || [],
      });
      return data.users || [];
    } catch (error) {
      return [];
    }
  },
};

export const mutations = {
  [types.SET_CONVERSATION_VIEWERS]($state, { conversationId, users }) {
    $state.records = {
      ...$state.records,
      [Number(conversationId)]: Array.isArray(users) ? users : [],
    };
  },
};

export { HEARTBEAT_MS };

export default {
  namespaced: true,
  state,
  getters,
  actions,
  mutations,
};
