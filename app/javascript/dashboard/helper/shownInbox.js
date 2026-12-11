// The inbox a conversation is shown under: its own, a WhatsApp group's replica included (#1138).
// Takes the conversation as the API sends it or camelcased, as some stores keep it.
export const shownInboxIds = chat => {
  const own = chat?.inbox_id ?? chat?.inboxId;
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
