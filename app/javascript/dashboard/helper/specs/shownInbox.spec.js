import {
  shownInboxIds,
  shownInboxes,
  shownInbox,
  combineInboxes,
} from '../shownInbox';

// Every conversation, a WhatsApp group's replica included, is shown under its own inbox (#1138).
const INBOXES = {
  1: { id: 1, name: 'Vendas', channel_type: 'Channel::Whatsapp' },
  2: { id: 2, name: 'Suporte', channel_type: 'Channel::Whatsapp' },
};
const getInbox = id => INBOXES[id] || {};
const label = count => `${count} inboxes`;

describe('shownInbox', () => {
  it('shows an ordinary conversation under its own inbox', () => {
    expect(shownInboxIds({ inbox_id: 1 })).toEqual([1]);
    expect(shownInbox({ inbox_id: 1 }, getInbox, label)).toEqual(INBOXES[1]);
  });

  it("shows a group's replica under its own inbox, camelcased or not", () => {
    const replica = { inboxId: 2, groupType: 'group', groupReplica: true };
    expect(shownInboxes(replica, getInbox)).toEqual([INBOXES[2]]);
    expect(shownInbox(replica, getInbox, label)).toEqual(INBOXES[2]);
  });

  it('names nothing for an inbox the reader does not have', () => {
    expect(shownInbox({ inbox_id: 99 }, getInbox, label)).toEqual({});
    expect(shownInbox(null, getInbox, label)).toEqual({});
    expect(combineInboxes([], label)).toEqual({});
  });

  it('combines several inboxes under a count', () => {
    expect(combineInboxes([INBOXES[1], INBOXES[2]], label)).toEqual({
      ...INBOXES[1],
      name: '2 inboxes',
      title: 'Vendas, Suporte',
    });
  });
});
