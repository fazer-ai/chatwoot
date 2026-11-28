import { mutations } from '../../conversations';
import actions from '../../conversations/actions';

vi.mock('shared/helpers/mitt', () => ({ emitter: { emit: vi.fn() } }));

// The cable delivers `message.updated` to `updateMessage`, which is the path a withheld file
// takes in a dashboard that already listed it under the conversation's files.
describe('a message update that withholds a listed file', () => {
  it('takes the file out of the shared files and the bubble', () => {
    const state = {
      allConversations: [
        {
          id: 1,
          messages: [
            {
              id: 9,
              conversation_id: 1,
              status: 'read',
              updated_at: '2026-11-28T10:00:00Z',
              attachments: [{ id: 1, data_url: 'a.png' }],
            },
          ],
        },
      ],
      selectedChatId: 1,
      attachments: { 1: [{ id: 1, message_id: 9, data_url: 'a.png' }] },
    };
    const commit = (type, payload) => mutations[type](state, payload);

    actions.updateMessage(
      { commit, dispatch: vi.fn(), rootGetters: {}, state },
      {
        id: 9,
        conversation_id: 1,
        status: 'read',
        updated_at: '2026-11-28T10:00:05Z',
        attachments: [{ id: 1, data_url: '', withheld: true }],
      }
    );

    expect(state.attachments[1]).toEqual([]);
    expect(state.allConversations[0].messages[0].attachments[0]).toEqual({
      id: 1,
      data_url: '',
      withheld: true,
    });
  });
});
