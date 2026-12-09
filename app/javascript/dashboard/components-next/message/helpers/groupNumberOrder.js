// The account's numbers a WhatsApp group thread names, in the order their colors follow. The
// order kept so far comes first and never changes. The inboxes the group is seen through join
// next, by id, then any number met only in the messages, in the order they are listed. The hidden
// inbox that holds the conversation is left out. Loading older pages only appends, so a color
// never moves to another number mid-read.
export const groupNumberOrder = ({
  kept = [],
  audienceInboxIds = [],
  messages = [],
  hiddenInboxId = null,
}) => {
  const order = [...kept];
  const known = new Set(order);
  const add = id => {
    if (!id || id === hiddenInboxId || known.has(id)) return;
    known.add(id);
    order.push(id);
  };
  [...audienceInboxIds].sort((a, b) => a - b).forEach(add);
  messages.forEach(message =>
    add(
      message.sentViaInboxId ??
        message.sent_via_inbox_id ??
        message.sendAsInboxId
    )
  );
  return order;
};
