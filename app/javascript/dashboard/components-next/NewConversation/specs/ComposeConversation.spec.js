import { shallowMount } from '@vue/test-utils';
import ComposeConversation from '../ComposeConversation.vue';
import Popover from 'dashboard/components-next/popover/Popover.vue';
import { useAlert } from 'dashboard/composables';

const { dispatch, getterValues } = vi.hoisted(() => ({
  dispatch: vi.fn(),
  getterValues: {
    'contacts/getContactById': { value: id => ({ id: Number(id) }) },
    'inboxes/getInboxes': { value: [] },
    'globalConfig/get': { value: { directUploadsEnabled: false } },
  },
}));

vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({ dispatch }),
  useMapGetter: key => getterValues[key],
  // The fork's per-inbox signatures read the current user and account through these.
  useStoreGetters: () => ({
    getCurrentUser: { value: {} },
    getCurrentAccountId: { value: 1 },
  }),
}));

vi.mock('dashboard/composables', () => ({ useAlert: vi.fn() }));

vi.mock('vue-router', () => ({
  useRouter: () => ({ push: vi.fn() }),
  useRoute: () => ({ params: { accountId: '1' } }),
}));

vi.mock('dashboard/composables/useUISettings', () => ({
  useUISettings: () => ({ fetchSignatureFlagFromUISettings: vi.fn() }),
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

describe('ComposeConversation', () => {
  beforeEach(() => {
    dispatch.mockClear();
  });

  it('fetches the contactable inboxes of the contact when the popover opens', () => {
    const wrapper = shallowMount(ComposeConversation, {
      props: { contactId: '48213' },
    });

    wrapper.findComponent(Popover).vm.$emit('show');

    expect(dispatch).toHaveBeenCalledWith(
      'contacts/fetchContactableInbox',
      '48213'
    );
  });

  it('does not fetch contactable inboxes when no contact is preselected', () => {
    const wrapper = shallowMount(ComposeConversation);

    wrapper.findComponent(Popover).vm.$emit('show');

    expect(dispatch).toHaveBeenCalledWith('inboxes/get');
    expect(dispatch).not.toHaveBeenCalledWith(
      'contacts/fetchContactableInbox',
      expect.anything()
    );
  });
  // A WhatsApp group's conversation is kept in the account's system inbox, so it comes back
  // under another inbox than the one picked, and every file after the first names the picked
  // inbox's number, as the first one does on the server.
  describe('files after the first one', () => {
    const files = [
      { resource: { file: 'second' }, blobSignedId: 'b2' },
      { resource: { file: 'third' }, blobSignedId: 'b3' },
    ];
    const payload = { inboxId: 7, contactId: 5, message: { content: 'oi' } };

    const send = (conversation, sendResult = () => Promise.resolve()) => {
      dispatch.mockImplementation(action => {
        if (action === 'contactConversations/create')
          return Promise.resolve(conversation);
        if (action === 'sendMessageWithData') return sendResult();
        return Promise.resolve();
      });
      // What the conversation form emits on submit (ComposeNewConversationForm#handleSendMessage).
      const wrapper = shallowMount(ComposeConversation, {
        global: {
          stubs: { Popover: { template: '<div />', methods: { hide() {} } } },
        },
      });
      return wrapper.vm.$.setupState.createConversation({
        payload,
        followUpFiles: files,
        isFromWhatsApp: false,
      });
    };

    const sent = () =>
      dispatch.mock.calls
        .filter(([action]) => action === 'sendMessageWithData')
        .map(([, message]) => message);

    beforeEach(() => useAlert.mockClear());

    it('names the picked number on each one in a group', async () => {
      await send({ id: 3, account_id: 1, inbox_id: 99 });

      expect(sent()).toHaveLength(2);
      sent().forEach(message => expect(message.sendAsInboxId).toBe(7));
    });

    it('names no number outside a group', async () => {
      await send({ id: 3, account_id: 1, inbox_id: 7 });

      expect(sent()).toHaveLength(2);
      sent().forEach(message => expect(message.sendAsInboxId).toBeUndefined());
    });

    it('does not report success when one of them is refused', async () => {
      const result = await send({ id: 3, account_id: 1, inbox_id: 99 }, () =>
        Promise.reject(new Error('send_as_not_allowed'))
      );

      expect(result).toBe(true);
      expect(useAlert).not.toHaveBeenCalledWith(
        'COMPOSE_NEW_CONVERSATION.FORM.SUCCESS_MESSAGE',
        expect.anything()
      );
      expect(useAlert).toHaveBeenCalledWith(
        'COMPOSE_NEW_CONVERSATION.FORM.FOLLOW_UP_FAILED',
        expect.anything()
      );
    });
  });
});
