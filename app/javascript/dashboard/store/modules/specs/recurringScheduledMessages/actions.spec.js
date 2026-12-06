import { actions } from '../../recurringScheduledMessages';
import RecurringScheduledMessagesAPI from '../../../../api/recurringScheduledMessages';

describe('#recurringScheduledMessages actions', () => {
  describe('#delete', () => {
    it('rethrows the request error, so the reason the server gave reaches the screen', async () => {
      const commit = vi.fn();
      const error = { response: { data: { error: 'sem acesso ao número' } } };
      vi.spyOn(RecurringScheduledMessagesAPI, 'delete').mockRejectedValue(
        error
      );

      await expect(
        actions.delete(
          { commit },
          { conversationId: '7', recurringScheduledMessageId: 3 }
        )
      ).rejects.toBe(error);
    });
  });
});
