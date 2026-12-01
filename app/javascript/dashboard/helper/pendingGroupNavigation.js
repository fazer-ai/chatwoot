// Simple module-level store for pending group creation navigation.
// When a group is created, the group JID is stored here. When the
// conversation.created websocket event arrives matching that JID,
// the ActionCable handler emits a NAVIGATE_TO_GROUP bus event.

let pendingJid = null;
let timeout = null;
// Group conversations announced recently, by group JID, whether or not the current list took
// them in: a filtered list or another inbox's view leaves them out of the store.
const announced = new Map();
const ANNOUNCED_LIMIT = 20;

const TIMEOUT_MS = 30_000; // 30 seconds to receive the GROUP_CREATE event

export const pendingGroupNavigation = {
  set(groupJid) {
    pendingJid = groupJid;
    clearTimeout(timeout);
    timeout = setTimeout(() => {
      pendingJid = null;
    }, TIMEOUT_MS);
  },

  // The conversation may be here already: the group's join event or its first roster sync
  // can broadcast it before the create request answers. Returns its id when it is, and
  // otherwise waits for it like `set`.
  findOrWait(groupJid, conversations = []) {
    if (announced.has(groupJid)) return announced.get(groupJid);
    const existing = conversations.find(
      conversation => conversation.meta?.sender?.identifier === groupJid
    );
    if (existing) return existing.id;
    this.set(groupJid);
    return null;
  },

  remember(groupJid, conversationId) {
    if (!groupJid?.endsWith('@g.us')) return;
    announced.delete(groupJid);
    announced.set(groupJid, conversationId);
    if (announced.size > ANNOUNCED_LIMIT) {
      announced.delete(announced.keys().next().value);
    }
  },

  forget() {
    announced.clear();
  },

  consume() {
    const jid = pendingJid;
    pendingJid = null;
    clearTimeout(timeout);
    return jid;
  },
};
