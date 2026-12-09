import {
  shownInboxIds,
  shownInboxes,
  shownInbox,
  combineInboxes,
} from '../shownInbox';

// A WhatsApp group's conversation is never named after the hidden system inbox it is kept in, but
// after the real inboxes the reader sees (#1091).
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

  it('shows a group under the real inboxes it is seen through, never the system inbox', () => {
    const group = {
      inbox_id: 99,
      group_type: 'group',
      audience_inbox_ids: [99, 1, 2],
    };
    expect(shownInboxIds(group)).toEqual([1, 2]);
    expect(shownInbox(group, getInbox, label)).toEqual({
      ...INBOXES[1],
      name: '2 inboxes',
      title: 'Vendas, Suporte',
    });
  });

  it('names the one real inbox the reader sees, and drops those the store lacks', () => {
    const group = {
      inboxId: 99,
      groupType: 'group',
      audienceInboxIds: [99, 2, 7],
    };
    expect(shownInboxes(group, getInbox)).toEqual([INBOXES[2]]);
    expect(shownInbox(group, getInbox, label)).toEqual(INBOXES[2]);
  });

  it('keeps the real inbox a group was filed in before groups moved to the system inbox', () => {
    const group = { inbox_id: 2, group_type: 'group', audience_inbox_ids: [2] };
    expect(shownInbox(group, getInbox, label)).toEqual(INBOXES[2]);
  });

  it('names nothing for a group the reader sees through no inbox', () => {
    const group = {
      inbox_id: 99,
      group_type: 'group',
      audience_inbox_ids: [99],
    };
    expect(shownInbox(group, getInbox, label)).toEqual({});
    expect(shownInbox(null, getInbox, label)).toEqual({});
    expect(combineInboxes([], label)).toEqual({});
  });
});
