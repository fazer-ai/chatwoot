import { useGroupReplyNotice } from '../useGroupReplyNotice';
import ConversationApi from 'dashboard/api/inbox/conversation';

vi.mock('dashboard/api/inbox/conversation', () => ({
  default: { getGroupReplyNotice: vi.fn() },
}));

describe('useGroupReplyNotice', () => {
  beforeEach(() => vi.clearAllMocks());

  it('keeps the link asked for the open conversation and reason', async () => {
    ConversationApi.getGroupReplyNotice.mockResolvedValue({
      data: { reason: 'elsewhere', thread_id: 42 },
    });
    const { load, threadIdFor } = useGroupReplyNotice();

    await load(7, 'elsewhere');

    expect(ConversationApi.getGroupReplyNotice).toHaveBeenCalledWith(7);
    expect(threadIdFor(7, 'elsewhere')).toBe(42);
    expect(threadIdFor(7, 'group_off')).toBeNull();
  });

  it('asks nothing without a reason, and keeps no link when the request fails', async () => {
    const { load, threadIdFor } = useGroupReplyNotice();

    await load(8, null);
    expect(ConversationApi.getGroupReplyNotice).not.toHaveBeenCalled();

    ConversationApi.getGroupReplyNotice.mockRejectedValue(new Error('403'));
    await load(8, 'elsewhere');
    expect(threadIdFor(8, 'elsewhere')).toBeNull();
  });
});
