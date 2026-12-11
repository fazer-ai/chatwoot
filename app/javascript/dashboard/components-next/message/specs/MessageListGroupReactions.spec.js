import { ref } from 'vue';
import { shallowMount } from '@vue/test-utils';
import MessageList from '../MessageList.vue';
import Message from '../Message.vue';
import { setGroupReplicaTarget } from 'dashboard/helper/groupConsolidation';
import MessageApi from 'dashboard/api/inbox/message.js';

vi.mock('dashboard/api/inbox/message.js', () => ({
  default: {
    getPreviousMessages: vi.fn(() =>
      Promise.resolve({ data: { payload: [] } })
    ),
  },
}));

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
      consolidatedReplicas: [
        { id: 1, inbox_id: 101 },
        { id: 20, inbox_id: 102 },
      ],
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

  it("counts once a number's reaction and its echo in another replica", () => {
    const echo = reaction(52, 1, {
      message_type: 0,
      sender: { id: 99, type: 'contact' },
      content_attributes: {
        is_reaction: true,
        in_reply_to: 5,
        account_author_inbox_id: 102,
      },
    });

    expect(reactionsOnShown([shown, reaction(51, 20), echo])).toHaveLength(1);
  });

  it("marks as mine the reaction to a private note made in the note's replica", () => {
    setGroupReplicaTarget(1, 1);
    const note = { ...shown, id: 5, conversation_id: 20, private: true };
    const onNote = reaction(51, 20, {
      content_attributes: { is_reaction: true, in_reply_to: 5 },
    });

    const reactions = reactionsOnShown([note, onNote]);

    expect(reactions.map(item => item.isMine)).toEqual([true]);
  });

  it('does not place a reaction by a WhatsApp id several cards share', () => {
    const card = { ...shown, id: 6, created_at: 100 };

    const wrapper = shallowMount(MessageList, {
      props: { currentUserId: 7, messages: [shown, card, reaction(50, 20)] },
    });

    wrapper.findAllComponents(Message).forEach(item => {
      expect(item.props('reactions') || []).toHaveLength(0);
    });
  });

  it("fetches an older quoted row from the replying row's replica", () => {
    const reply = {
      ...shown,
      id: 60,
      conversation_id: 20,
      source_id: 'R1',
      content_attributes: { in_reply_to: 3, in_reply_to_external_id: 'OLD' },
    };

    shallowMount(MessageList, {
      props: { currentUserId: 7, messages: [reply] },
    });

    expect(MessageApi.getPreviousMessages).toHaveBeenCalledWith(
      expect.objectContaining({ conversationId: 20 })
    );
  });
});
