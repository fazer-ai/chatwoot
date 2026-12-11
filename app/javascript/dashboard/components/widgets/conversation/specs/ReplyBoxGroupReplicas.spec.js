import ReplyBox from '../ReplyBox.vue';
import MessagesView from '../MessagesView.vue';
import {
  groupReplicaTarget,
  setGroupReplicaTarget,
} from 'dashboard/helper/groupConsolidation';

const mockAlert = vi.fn();
vi.mock('dashboard/composables', async () => {
  const actual = await vi.importActual('dashboard/composables');
  return { ...actual, useAlert: (...args) => mockAlert(...args) };
});

// A WhatsApp group's consolidated view (#1131) writes a reply in the replica picked under "Send as".
// What it cannot do is move a note out of its replica, or run a macro on a replica it could not load
// (#1135). These read the component's options with a context of their own, as ReplyBox itself is
// too wide to mount for it.
const REPLICAS = [
  { id: 10, inbox_id: 1, reply_open: true },
  { id: 20, inbox_id: 2, reply_open: true },
];

const noteReplyConversationId = context =>
  ReplyBox.computed.noteReplyConversationId.call(context);

const payloadFor = (context, payload) =>
  ReplyBox.methods.setSendAsInPayload.call(context, payload);

describe('ReplyBox in a consolidated WhatsApp group', () => {
  beforeEach(() => mockAlert.mockReset());

  describe('a note answering a private note', () => {
    const base = {
      isPrivate: true,
      sendingConversationId: 10,
      consolidatedReplicas: REPLICAS,
    };

    it("is written in the note's own replica, whatever Send as holds", () => {
      const context = {
        ...base,
        inReplyTo: { id: 5, private: true, conversation_id: 20 },
      };
      context.noteReplyConversationId = noteReplyConversationId(context);

      expect(context.noteReplyConversationId).toBe(20);
      expect(
        payloadFor(
          { ...context, sendingReplica: REPLICAS[0], sendAsInboxId: null },
          { conversationId: 10, private: true, message: 'oi' }
        )
      ).toEqual({ conversationId: 20, private: true, message: 'oi' });
    });

    it('stays where it is when the note is in the replica it goes to', () => {
      expect(
        noteReplyConversationId({
          ...base,
          inReplyTo: { id: 5, private: true, conversation_id: 10 },
        })
      ).toBeNull();
    });

    it('never goes to a conversation outside the replicas the person sees', () => {
      expect(
        noteReplyConversationId({
          ...base,
          inReplyTo: { id: 5, private: true, conversation_id: 30 },
        })
      ).toBeNull();
    });

    it('does not apply to a public reply, nor to a note quoting a public message', () => {
      expect(
        noteReplyConversationId({
          ...base,
          isPrivate: false,
          inReplyTo: { id: 5, private: true, conversation_id: 20 },
        })
      ).toBeNull();
      expect(
        noteReplyConversationId({
          ...base,
          inReplyTo: { id: 5, private: false, conversation_id: 20 },
        })
      ).toBeNull();
    });

    it('leaves a public reply on the Send as replica', () => {
      expect(
        payloadFor(
          {
            noteReplyConversationId: 20,
            sendingReplica: REPLICAS[0],
            sendAsInboxId: null,
            isGroupSendAsThread: false,
          },
          { conversationId: 99, private: false, message: 'oi' }
        )
      ).toEqual({ conversationId: 10, private: false, message: 'oi' });
    });
  });

  describe('a macro run through Send as', () => {
    const contextWith = ({ loaded }) => {
      const store = {
        getters: {
          getConversationById: vi.fn(() => (loaded ? { id: 20 } : undefined)),
        },
        dispatch: vi.fn(() => Promise.resolve()),
      };
      return {
        sendingConversationId: 20,
        $store: store,
        $t: key => key,
        macroExecution: { execute: vi.fn(() => null) },
        $refs: { resolveAttributesModal: { open: vi.fn() } },
      };
    };

    it('does not run, and says so, when the replica fails to load', async () => {
      const context = contextWith({ loaded: false });

      await ReplyBox.methods.onExecuteMacro.call(context, { id: 3 });

      expect(context.$store.dispatch).toHaveBeenCalledWith(
        'getConversation',
        20
      );
      expect(context.macroExecution.execute).not.toHaveBeenCalled();
      expect(context.$refs.resolveAttributesModal.open).not.toHaveBeenCalled();
      expect(mockAlert).toHaveBeenCalledWith(
        'CONVERSATION.GROUP_REPLICAS.MACRO_TARGET_UNAVAILABLE'
      );
    });

    it('runs on the loaded replica', async () => {
      const context = contextWith({ loaded: true });

      await ReplyBox.methods.onExecuteMacro.call(context, { id: 3 });

      expect(context.macroExecution.execute).toHaveBeenCalledWith(
        { id: 3 },
        20
      );
      expect(mockAlert).not.toHaveBeenCalled();
    });
  });
});

describe('the Send as pick reaching the timeline', () => {
  afterEach(() => setGroupReplicaTarget(1, null));

  it('is published for the opened chat, and cleared with the pick', () => {
    const context = { currentChat: { id: 1 } };
    const { handler } = ReplyBox.watch.sendingReplica;

    handler.call(context, { id: 20 });
    expect(groupReplicaTarget(1)).toBe(20);

    handler.call(context, null);
    expect(groupReplicaTarget(1)).toBeNull();
  });

  it('sends a reaction through it, and a note reaction to the note replica', () => {
    setGroupReplicaTarget(1, 20);
    const context = {
      currentChat: {
        id: 1,
        messages: [
          { id: 5, conversation_id: 30 },
          { id: 6, conversation_id: 30, private: true },
        ],
      },
    };
    const target = MessagesView.methods.reactionTargetConversationId;

    expect(target.call(context, 5)).toBe(20);
    expect(target.call(context, 6)).toBe(30);
  });
});
