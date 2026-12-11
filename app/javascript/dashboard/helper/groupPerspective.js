// The inbox a conversation's channel features are read from: its own. A WhatsApp group is answered
// in its replica of each inbox (#1138), a conversation of a real inbox like any other, so there is
// no other number to read it through.
export const chatInboxId = chat => chat?.inbox_id ?? null;

// The inbox the group panel acts as: the conversation's own.
export const panelInboxId = chat => chatInboxId(chat);
