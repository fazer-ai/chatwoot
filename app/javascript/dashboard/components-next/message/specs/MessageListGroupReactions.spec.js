import { ref } from 'vue';
import { shallowMount } from '@vue/test-utils';
import MessageList from '../MessageList.vue';
import Message from '../Message.vue';
import { setGroupReplicaTarget } from 'dashboard/helper/groupConsolidation';

const chat = ref(null);
const conversationsState = { currentInbox: null };
vi.mock('dashboard/composables/store.js', () => ({
  useMapGetter: () => chat,
  useStore: () => ({ state: { conversations: conversationsState } }),
}));

// A WhatsApp group's consolidated view (#1131) shows each group message once, while each replica's
// number reacts to its own row of it (#1135).
const shown = {
  id: 5,
  conversation_id: 1,
  source_id: 'M1',
  message_type: 0,
  content: 'texto',
  created_at: 100,
  content_attributes: {},
};
const reaction = (id, conversationId, extra = {}) => ({
  id,
  conversation_id: conversationId,
  message_type: 1,
  content: '👍',
  created_at: 101,
  sender: { id: 7, type: 'user' },
  content_attributes: {
    is_reaction: true,
    in_reply_to: id + 1000,
    in_reply_to_external_id: 'M1',
  },
  ...extra,
});

const reactionsOnShown = messages => {
  const wrapper = shallowMount(MessageList, {
    props: { currentUserId: 7, messages },
  });
  const bubble = wrapper
    .findAllComponents(Message)
    .find(item => item.props('id') === 5);
  return bubble.props('reactions');
};

describe('MessageList reactions in a consolidated WhatsApp group', () => {
  beforeEach(() => {
    chat.value = {
      id: 1,
      group_replica: true,
      consolidatedReplicas: [{ id: 1 }, { id: 20 }],
    };
    conversationsState.currentInbox = null;
  });
  afterEach(() => setGroupReplicaTarget(1, null));

  it("shows a reaction another replica's number made to its own row on the row shown", () => {
    expect(reactionsOnShown([shown, reaction(50, 20)])).toHaveLength(1);
  });

  it('marks as mine only the reaction of the replica reactions go through', () => {
    setGroupReplicaTarget(1, 20);

    const reactions = reactionsOnShown([
      shown,
      reaction(50, 1),
      reaction(51, 20),
    ]);

    expect(reactions.map(item => [item.id, item.isMine])).toEqual([
      [50, false],
      [51, true],
    ]);
  });

  it('keeps the agent reaction as mine outside a consolidated view', () => {
    conversationsState.currentInbox = 3;
    setGroupReplicaTarget(1, 20);

    const reactions = reactionsOnShown([shown, reaction(50, 1)]);

    expect(reactions.map(item => item.isMine)).toEqual([true]);
  });
});
