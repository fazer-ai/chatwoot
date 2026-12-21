import { ref } from 'vue';
import { shallowMount } from '@vue/test-utils';
import { createStore } from 'vuex';
import MessagesView from '../MessagesView.vue';
import { CONTACT_CONVERSATION_NAVIGATION } from 'dashboard/composables/useContactConversationNavigation';

vi.mock('dashboard/composables/useAdmin', () => ({
  useAdmin: () => ({ isAdmin: { value: false } }),
}));

const mountView = chat => {
  const store = createStore({
    getters: {
      getSelectedChat: () => chat,
      getCurrentUserID: () => 1,
      getCurrentUser: () => ({ id: 1 }),
      getAllMessagesLoaded: () => true,
      'globalConfig/isMetaMessageSendingDisabled': () => false,
      'inboxes/getInbox': () => () => ({ id: 1, channel_type: 'Channel::Api' }),
      'inboxes/getInstagramInboxByInstagramId': () => () => undefined,
      'conversationTypingStatus/getUserList': () => () => [],
    },
  });
  store.dispatch = vi.fn().mockResolvedValue();
  return shallowMount(MessagesView, {
    global: {
      plugins: [store],
      mocks: { $t: key => key },
      provide: {
        [CONTACT_CONVERSATION_NAVIGATION]: {
          olderConversation: ref(null),
          newerConversation: ref(null),
          isReadingHistory: ref(false),
          latestConversation: ref(null),
          leaveReadingMode: () => {},
          openConversation: () => {},
          buildConversationPath: () => '',
        },
      },
      stubs: {
        MessageList: { template: '<ul><slot name="beforeAll" /></ul>' },
      },
    },
  });
};

describe('MessagesView of a conversation that came from an ad', () => {
  it('leaves the ad to the message that brought it', () => {
    const wrapper = mountView({
      id: 1,
      inbox_id: 1,
      messages: [],
      dataFetched: true,
      additional_attributes: {
        referral: { source_type: 'ad', title: 'Guitar lessons' },
      },
    });

    expect(wrapper.find('ul').exists()).toBe(true);
    expect(wrapper.findComponent({ name: 'ReferralBubble' }).exists()).toBe(
      false
    );
    expect(wrapper.html()).not.toContain('referral');
  });
});
