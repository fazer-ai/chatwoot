// The inbox a conversation is shown under (#1091). A WhatsApp group's conversation is kept in a
// hidden system inbox, which is never named: it is shown under the real inboxes the group is seen
// through (`audience_inbox_ids`, already narrowed by the server to those the reader sees) that the
// reader has in the store. Any other conversation is shown under its own inbox. Takes the
// conversation as the API sends it or camelcased, as some stores keep it.
const field = (chat, snake, camel) => chat?.[snake] ?? chat?.[camel];

export const shownInboxIds = chat => {
  if (!chat) return [];
  const own = field(chat, 'inbox_id', 'inboxId');
  if (field(chat, 'group_type', 'groupType') !== 'group') {
    return own ? [own] : [];
  }
  const ids = field(chat, 'audience_inbox_ids', 'audienceInboxIds') || [];
  const others = ids.filter(id => id !== own);
  // A group filed in a real inbox before groups moved to the system inbox has only that inbox as
  // its audience, and keeps it. The system inbox is never in the store, so it never resolves.
  if (others.length) return others;
  return own ? [own] : [];
};

export const shownInboxes = (chat, getInbox) =>
  shownInboxIds(chat)
    .map(id => getInbox(id))
    .filter(inbox => inbox && inbox.id);

// One inbox to hand a card or a label: the conversation's only shown inbox, or, for a group seen
// through several, the first one renamed `countLabel(n)` ("2 inboxes") with every name in `title`
// for the hover. An empty object when the reader sees none.
export const combineInboxes = (inboxes, countLabel) => {
  if (inboxes.length === 0) return {};
  if (inboxes.length === 1) return inboxes[0];
  return {
    ...inboxes[0],
    name: countLabel(inboxes.length),
    title: inboxes.map(inbox => inbox.name).join(', '),
  };
};

export const shownInbox = (chat, getInbox, countLabel) =>
  combineInboxes(shownInboxes(chat, getInbox), countLabel);
