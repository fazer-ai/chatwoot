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
const REPLICAS_VIEW = [
  { id: 1, inbox_id: 1, reply_open: true },
  { id: 20, inbox_id: 2, reply_open: true },
];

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

    it("goes to the note's replica even when the replicas panel failed to load", () => {
      expect(
        noteReplyConversationId({
          ...base,
          consolidatedReplicas: [],
          inReplyTo: { id: 5, private: true, conversation_id: 30 },
        })
      ).toBe(30);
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
    it('runs on the Send as replica and opens the prompt it returns', async () => {
      const pending = { missing: ['cpf'], customAttributes: { cpf: '' } };
      const context = {
        sendingConversationId: 20,
        macroExecution: { executeOn: vi.fn(() => Promise.resolve(pending)) },
        $refs: { resolveAttributesModal: { open: vi.fn() } },
      };

      await ReplyBox.methods.onExecuteMacro.call(context, { id: 3 });

      expect(context.macroExecution.executeOn).toHaveBeenCalledWith(
        { id: 3 },
        20
      );
      expect(context.$refs.resolveAttributesModal.open).toHaveBeenCalledWith(
        ['cpf'],
        { cpf: '' }
      );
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

  it('is forgotten for the chat the composer leaves', () => {
    setGroupReplicaTarget(1, 20);
    const context = { sendingReplica: null, copilot: { reset: vi.fn() } };
    ReplyBox.watch.currentChat.call(
      new Proxy(context, {
        get: (target, key) => (key in target ? target[key] : () => {}),
        set: (target, key, value) => {
          target[key] = value;
          return true;
        },
      }),
      { id: 2 },
      { id: 1 }
    );

    expect(groupReplicaTarget(1)).toBeNull();
  });

  it('drops the quote of the chat left, even in note mode', () => {
    const context = {
      sendingReplica: null,
      isOnPrivateNote: true,
      conversationId: 2,
      inReplyTo: { id: 5, private: true, conversation_id: 30 },
      currentChat: { id: 2, messages: [] },
      copilot: { reset: vi.fn() },
    };
    context.fetchAndSetReplyTo = () =>
      ReplyBox.methods.fetchAndSetReplyTo.call(context);
    ReplyBox.watch.currentChat.call(
      new Proxy(context, {
        get: (target, key) => (key in target ? target[key] : () => {}),
        set: (target, key, value) => {
          target[key] = value;
          return true;
        },
      }),
      { id: 2 },
      { id: 1 }
    );

    expect(context.inReplyTo).toEqual({});
  });

  const consolidatedContext = (messages, replicas = REPLICAS_VIEW) => {
    const context = {
      currentChat: {
        id: 1,
        group_replica: true,
        consolidatedReplicas: replicas,
        messages,
      },
      $store: { state: { conversations: { currentInbox: null } } },
      currentUserId: 7,
    };
    context.viewReplicas = () =>
      MessagesView.methods.viewReplicas.call(context);
    context.reactionTargetConversationId = id =>
      MessagesView.methods.reactionTargetConversationId.call(context, id);
    return context;
  };

  it('sends a reaction through it, and a note reaction to the note replica', () => {
    setGroupReplicaTarget(1, 20);
    const context = consolidatedContext([
      { id: 5, conversation_id: 30 },
      { id: 6, conversation_id: 30, private: true },
    ]);
    const target = MessagesView.methods.reactionTargetConversationId;

    expect(target.call(context, 5)).toBe(20);
    expect(target.call(context, 6)).toBe(30);
  });

  it('ignores a pick that is not one of the view replicas, or outside a consolidated view', () => {
    setGroupReplicaTarget(1, 99);
    const target = MessagesView.methods.reactionTargetConversationId;

    expect(target.call(consolidatedContext([{ id: 5 }]), 5)).toBe(1);

    setGroupReplicaTarget(1, 20);
    const plain = consolidatedContext([{ id: 5 }]);
    plain.$store.state.conversations.currentInbox = 3;
    expect(target.call(plain, 5)).toBe(1);
  });

  it("toggles the reaction of the number it goes through, not another replica's", () => {
    setGroupReplicaTarget(1, 20);
    const viaA = {
      id: 50,
      conversation_id: 1,
      message_type: 1,
      sender: { id: 7, type: 'user' },
      content: '👍',
      content_attributes: { is_reaction: true, in_reply_to_external_id: 'M1' },
    };
    const viaB = { ...viaA, id: 51, conversation_id: 20 };
    const find = MessagesView.methods.findCurrentUserReaction;

    expect(find.call(consolidatedContext([viaA]), 5, 'M1')).toBeFalsy();
    expect(find.call(consolidatedContext([viaA, viaB]), 5, 'M1')).toEqual(viaB);
  });

  it("toggles a note's reaction in the note's replica, whatever Send as holds", () => {
    setGroupReplicaTarget(1, 1);
    const onNote = {
      id: 51,
      conversation_id: 20,
      message_type: 1,
      sender: { id: 7, type: 'user' },
      content: '👍',
      content_attributes: { is_reaction: true, in_reply_to: 6 },
    };
    const context = consolidatedContext([
      { id: 6, conversation_id: 20, private: true },
      onNote,
    ]);

    expect(
      MessagesView.methods.findCurrentUserReaction.call(context, 6)
    ).toEqual(onNote);
  });

  it("shows the quote of a reply written through another replica's own row", () => {
    const shown = { id: 5, source_id: 'M1', content: 'texto' };
    const reply = {
      id: 60,
      content_attributes: { in_reply_to: 9, in_reply_to_external_id: 'M1' },
    };
    const context = consolidatedContext([shown, reply]);

    expect(
      MessagesView.methods.getInReplyToMessage.call(context, reply)
    ).toEqual(shown);
  });
});
