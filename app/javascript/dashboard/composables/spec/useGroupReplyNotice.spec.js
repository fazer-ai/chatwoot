import { useGroupReplyNotice } from '../useGroupReplyNotice';
import ConversationApi from 'dashboard/api/inbox/conversation';

vi.mock('dashboard/api/inbox/conversation', () => ({
  default: { getGroupReplyNotice: vi.fn() },
}));

describe('useGroupReplyNotice', () => {
  beforeEach(() => vi.clearAllMocks());

  it('keeps the notice asked for the open conversation, replaced on each ask', async () => {
    const { load, noticeFor } = useGroupReplyNotice();
    ConversationApi.getGroupReplyNotice.mockResolvedValueOnce({
      data: { reason: 'group_off', thread_id: 42 },
    });
    await load(7);
    expect(ConversationApi.getGroupReplyNotice).toHaveBeenCalledWith(7);
    expect(noticeFor(7)).toEqual({ reason: 'group_off', thread_id: 42 });

    ConversationApi.getGroupReplyNotice.mockResolvedValueOnce({
      data: { reason: 'group_off', thread_id: null },
    });
    await load(7);
    expect(noticeFor(7)).toEqual({ reason: 'group_off', thread_id: null });
  });

  it('keeps the newest ask when an older answer arrives last', async () => {
    const { load, noticeFor } = useGroupReplyNotice();
    let answerOlder;
    ConversationApi.getGroupReplyNotice
      .mockImplementationOnce(
        () =>
          new Promise(resolve => {
            answerOlder = resolve;
          })
      )
      .mockResolvedValueOnce({
        data: { reason: 'elsewhere', thread_id: null },
      });

    const older = load(9);
    await load(9);
    answerOlder({ data: { reason: 'elsewhere', thread_id: 5 } });
    await older;

    expect(noticeFor(9)).toEqual({ reason: 'elsewhere', thread_id: null });
  });

  it('asks nothing without a conversation, and keeps nothing when the request fails', async () => {
    const { load, noticeFor } = useGroupReplyNotice();

    await load(null);
    expect(ConversationApi.getGroupReplyNotice).not.toHaveBeenCalled();

    ConversationApi.getGroupReplyNotice.mockRejectedValueOnce(new Error('401'));
    await load(8);
    expect(noticeFor(8)).toBeNull();
  });
});
