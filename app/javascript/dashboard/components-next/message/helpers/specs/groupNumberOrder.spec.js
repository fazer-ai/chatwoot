import { groupNumberOrder } from '../groupNumberOrder';

describe('groupNumberOrder', () => {
  it('lists the group inboxes by id, then the numbers met only in messages', () => {
    expect(
      groupNumberOrder({
        audienceInboxIds: [20, 9, 12],
        messages: [{ sentViaInboxId: 30 }, { sentViaInboxId: 12 }],
        hiddenInboxId: 9,
      })
    ).toEqual([12, 20, 30]);
  });

  // An agent who sees inbox 20 only: an older page naming inbox 10 must not take 20's color.
  it('only appends when older pages bring another number', () => {
    const first = groupNumberOrder({
      audienceInboxIds: [20],
      messages: [{ sentViaInboxId: 20 }],
    });
    const afterOlderPage = groupNumberOrder({
      kept: first,
      audienceInboxIds: [20],
      messages: [{ sentViaInboxId: 10 }, { sentViaInboxId: 20 }],
    });

    expect(first).toEqual([20]);
    expect(afterOlderPage).toEqual([20, 10]);
  });

  it('keeps the place of a number met first in a later page', () => {
    const first = groupNumberOrder({ messages: [{ sentViaInboxId: 30 }] });
    const afterOlderPage = groupNumberOrder({
      kept: first,
      messages: [{ sentViaInboxId: 25 }, { sentViaInboxId: 30 }],
    });

    expect(afterOlderPage).toEqual([30, 25]);
  });

  it('counts the number picked for a reply still on its way', () => {
    expect(
      groupNumberOrder({ messages: [{ sendAsInboxId: 7 }, { content: 'x' }] })
    ).toEqual([7]);
  });
});
