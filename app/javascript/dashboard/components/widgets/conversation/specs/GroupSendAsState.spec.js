import ReplyBox from '../ReplyBox.vue';
import MessagesView from '../MessagesView.vue';
import {
  sendAsReplica,
  setGroupReplicaTarget,
} from 'dashboard/helper/groupConsolidation';

// In a WhatsApp group's consolidated view (#1131) the reply leaves through the replica picked under
// "Send as", so what the view says about replying is that replica's (#1156): the reply notice and
// its reason, the announcement-only and groups-disabled notices, the reactions offered, and the
// signature. These read the components' options with a context of their own, as ReplyBox and
// MessagesView are too wide to mount for it.

const SESSION = { channel_type: 'Channel::Whatsapp', provider: 'baileys' };
const INBOXES = {
  1: { id: 1, ...SESSION, capabilities: ['groups', 'reactions'] },
  2: { id: 2, ...SESSION, capabilities: [] },
};

// The open replica (1, inbox 1) answers; the other (20, inbox 2) does not, its number left.
const REPLICAS = [
  { id: 1, inbox_id: 1, reply_open: true, group_reply_reason: null },
  { id: 20, inbox_id: 2, reply_open: false, group_reply_reason: 'number_left' },
];

// A context whose computed properties are read through the component's own definitions.
const withComputed = (component, base, names) => {
  const context = { ...base };
  names.forEach(name => {
    Object.defineProperty(context, name, {
      get: () => component.computed[name].call(context),
      configurable: true,
    });
  });
  return context;
};

const VIEW_COMPUTED = [
  'sendingReplica',
  'sendingInboxId',
  'sendingInbox',
  'canReplyThroughSendingReplica',
  'groupReplyReason',
  'isSendingInboxSessionWhatsApp',
  'inboxSupportsReactions',
  'isGroupsDisabled',
  'groupMembersMeta',
  'isInboxAdminInCurrentGroup',
  'isGroupMembersLoaded',
  'isAnnouncementModeRestricted',
  'groupMembers',
  'groupContactId',
  'currentContact',
  'isGroupConversation',
];

const viewFor = ({ chat = {}, meta = {}, contact = {} } = {}) =>
  withComputed(
    MessagesView,
    {
      currentChat: {
        id: 1,
        group_replica: true,
        group_type: 'group',
        can_reply: true,
        group_reply_reason: null,
        meta: { sender: { id: 7 } },
        consolidatedReplicas: REPLICAS,
        ...chat,
      },
      inboxId: 1,
      inbox: INBOXES[1],
      $store: {
        state: { conversations: { currentInbox: null } },
        getters: {
          'inboxes/getInbox': id => INBOXES[id],
          'groupMembers/getGroupMembersMeta': (_contactId, inboxId) =>
            meta[inboxId],
          'groupMembers/getGroupMembers': () => [],
          'contacts/getContact': () => contact,
        },
      },
    },
    VIEW_COMPUTED
  );

describe('the consolidated view of a group, with a replica picked under Send as', () => {
  afterEach(() => {
    setGroupReplicaTarget(1, null);
    setGroupReplicaTarget(20, null);
  });

  it('reads the reply notice and its reason from the picked replica', () => {
    const view = viewFor();
    expect(view.canReplyThroughSendingReplica).toBe(true);
    expect(view.groupReplyReason).toBeNull();

    setGroupReplicaTarget(1, 20);
    expect(view.canReplyThroughSendingReplica).toBe(false);
    expect(view.groupReplyReason).toBe('number_left');
  });

  it('drops the opened replica notice when the picked one answers', () => {
    const view = viewFor({
      chat: { id: 20, can_reply: false, group_reply_reason: 'number_left' },
    });
    view.inboxId = 2;
    view.inbox = INBOXES[2];
    expect(view.canReplyThroughSendingReplica).toBe(false);
    expect(view.groupReplyReason).toBe('number_left');

    setGroupReplicaTarget(20, 1);
    expect(view.canReplyThroughSendingReplica).toBe(true);
    expect(view.groupReplyReason).toBeNull();
    expect(view.isGroupsDisabled).toBe(false);
  });

  it('offers the reactions and says groups are off by the picked replica inbox', () => {
    const view = viewFor();
    expect(view.inboxSupportsReactions).toBe(true);
    expect(view.isGroupsDisabled).toBe(false);

    setGroupReplicaTarget(1, 20);
    expect(view.inboxSupportsReactions).toBe(false);
    expect(view.isGroupsDisabled).toBe(true);
  });

  it('asks whether the picked replica number is an admin of an announcement-only group', () => {
    const view = viewFor({
      contact: { additional_attributes: { announce: true } },
      meta: { 1: { is_inbox_admin: false }, 2: { is_inbox_admin: true } },
    });
    expect(view.isAnnouncementModeRestricted).toBe(true);

    setGroupReplicaTarget(1, 20);
    expect(view.isAnnouncementModeRestricted).toBe(false);
  });

  it('ignores a pick outside a consolidated view', () => {
    setGroupReplicaTarget(1, 20);
    const view = viewFor();
    view.$store.state.conversations.currentInbox = 1;

    expect(view.sendingReplica).toBeNull();
    expect(view.groupReplyReason).toBeNull();
    expect(view.inboxSupportsReactions).toBe(true);
  });
});

describe('sendAsReplica', () => {
  afterEach(() => setGroupReplicaTarget(1, null));

  it('is the picked replica, and nothing when the opened one is picked or the pick is stale', () => {
    const chat = { id: 1 };
    expect(sendAsReplica(chat, REPLICAS)).toBeNull();

    setGroupReplicaTarget(1, 20);
    expect(sendAsReplica(chat, REPLICAS)).toEqual(REPLICAS[1]);

    setGroupReplicaTarget(1, 99);
    expect(sendAsReplica(chat, REPLICAS)).toBeNull();
  });
});

describe('the composer with a replica picked under Send as', () => {
  const SETTINGS = {
    1: { position: 'bottom', separator: '--' },
    2: { position: 'top', separator: 'blank' },
  };

  const composerFor = sendingReplica =>
    withComputed(
      ReplyBox,
      {
        sendingReplica,
        inboxId: 1,
        isOnPrivateNote: false,
        currentChat: { id: 1, group_reply_reason: null },
        getSignatureSettingsForInbox: id => SETTINGS[id],
        getSignatureForInbox: id => `assinatura ${id}`,
        $t: key => key,
      },
      [
        'replyInboxId',
        'messageSignature',
        'signaturePosition',
        'signatureSeparator',
        'sendingGroupReplyReason',
      ]
    );

  it("signs with the picked replica inbox's signature, position and separator", () => {
    const opened = composerFor(null);
    expect([
      opened.messageSignature,
      opened.signaturePosition,
      opened.signatureSeparator,
    ]).toEqual(['assinatura 1', 'bottom', '--']);

    const picked = composerFor(REPLICAS[1]);
    expect([
      picked.messageSignature,
      picked.signaturePosition,
      picked.signatureSeparator,
    ]).toEqual(['assinatura 2', 'top', 'blank']);
  });

  it("says why the picked replica cannot be answered in the editor's placeholder", () => {
    expect(composerFor(null).sendingGroupReplyReason).toBeNull();

    const picked = composerFor(REPLICAS[1]);
    expect(picked.sendingGroupReplyReason).toBe('number_left');
    picked.isGroupsDisabled = false;
    picked.isAnnouncementModeRestricted = false;
    picked.isEditorDisabled = true;
    picked.isAWhatsAppChannel = true;
    expect(ReplyBox.computed.messagePlaceHolder.call(picked)).toBe(
      'CONVERSATION.FOOTER.GROUP_REPLY_RESTRICTED'
    );
  });
});

// A replica held by an agent bot or an assistant while pending leaves the editor on private notes. In
// the consolidated view that is the replica picked under "Send as", not the opened one (#1158).
describe('the bot lock with a replica picked under Send as', () => {
  const OPENED_FREE = {
    id: 1,
    status: 'open',
    meta: { assignee_type: 'User' },
  };
  const OPENED_HELD = {
    id: 1,
    status: 'pending',
    meta: { assignee_type: 'AgentBot' },
  };
  const PICKED_HELD = { id: 20, status: 'pending', assignee_type: 'AgentBot' };
  const PICKED_ASSISTANT = {
    id: 20,
    status: 'pending',
    assignee_type: 'Captain::Assistant',
  };
  const PICKED_FREE = { id: 20, status: 'pending', assignee_type: 'User' };

  const composerFor = (currentChat, sendingReplica) =>
    withComputed(
      ReplyBox,
      {
        currentChat,
        sendingReplica,
        canReplyThroughSendingReplica: true,
        isAWhatsAppChannel: true,
        isAPIInbox: false,
        isMetaMessageSendingDisabled: false,
        isAnInstagramChannel: false,
        replyType: 'reply',
      },
      [
        'isAIOwnedPendingConversation',
        'isWithinMessagingWindow',
        'isInstagramReplyRestricted',
        'canSendPublicReply',
        'isPrivate',
        'isOnPrivateNote',
      ]
    );

  it('locks the reply when the picked replica is pending with a bot or an assistant, the opened one free', () => {
    [PICKED_HELD, PICKED_ASSISTANT].forEach(picked => {
      const composer = composerFor(OPENED_FREE, picked);
      expect(composer.isAIOwnedPendingConversation).toBe(true);
      expect(composer.canSendPublicReply).toBe(false);
      expect(composer.isOnPrivateNote).toBe(true);
    });
  });

  it('frees the reply when the picked replica has no bot, the opened one held', () => {
    const composer = composerFor(OPENED_HELD, PICKED_FREE);
    expect(composer.isAIOwnedPendingConversation).toBe(false);
    expect(composer.canSendPublicReply).toBe(true);
    expect(composer.isOnPrivateNote).toBe(false);
  });

  it('reads the opened conversation when nothing else is picked', () => {
    expect(composerFor(OPENED_HELD, null).isAIOwnedPendingConversation).toBe(
      true
    );
    expect(composerFor(OPENED_FREE, null).isAIOwnedPendingConversation).toBe(
      false
    );
  });
});
