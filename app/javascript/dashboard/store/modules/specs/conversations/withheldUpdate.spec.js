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

describe('a stale copy arriving after a file was withheld', () => {
  const staleMessage = () => ({
    id: 9,
    conversation_id: 2,
    attachments: [
      {
        id: 5,
        message_id: 9,
        file_type: 'audio',
        data_url: 'old.ogg',
        meta: { transcribed_text: 'what was said' },
      },
    ],
  });
  const withheldState = () => {
    const state = {
      allConversations: [{ id: 2, messages: [] }],
      selectedChatId: 1,
      attachments: {},
      withheldAttachmentIds: {},
    };
    mutations.REMOVE_WITHHELD_ATTACHMENTS(state, {
      conversation_id: 2,
      attachments: [{ id: 5, withheld: true }],
    });
    return state;
  };
  const expectWithheld = attachment =>
    expect(attachment).toEqual(
      expect.objectContaining({
        id: 5,
        withheld: true,
        data_url: '',
        meta: {},
      })
    );

  it('marks the file in a conversation list that left before the withholding', () => {
    const state = withheldState();

    mutations.SET_ALL_CONVERSATION(state, [
      { id: 2, messages: [staleMessage()] },
    ]);

    expectWithheld(state.allConversations[0].messages[0].attachments[0]);
  });

  it('marks the file in older pages and in a replaced list', () => {
    const state = withheldState();
    state.allConversations[0].messages = [];

    mutations.SET_PREVIOUS_CONVERSATIONS(state, {
      id: 2,
      data: [staleMessage()],
    });
    expectWithheld(state.allConversations[0].messages[0].attachments[0]);

    mutations.REPLACE_CONVERSATION_LIST(state, [
      { id: 2, messages: [staleMessage()] },
    ]);
    expectWithheld(state.allConversations[0].messages[0].attachments[0]);
  });

  it('marks the file in a message snapshot delivered late', () => {
    const state = withheldState();

    mutations.ADD_MESSAGE(state, staleMessage());

    expectWithheld(state.allConversations[0].messages[0].attachments[0]);
  });
});
