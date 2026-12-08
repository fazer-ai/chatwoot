import { ref } from 'vue';
import { shallowMount } from '@vue/test-utils';
import Message from '../Message.vue';
import { setGroupPerspective } from 'dashboard/helper/groupPerspective';

const INBOXES = {
  1: { id: 1, name: 'Comercial', channel_type: 'Channel::Whatsapp' },
  2: { id: 2, name: 'Suporte', channel_type: 'Channel::Whatsapp' },
};

vi.mock('vue-i18n', () => ({ useI18n: () => ({ t: key => key }) }));
vi.mock('vue-router', () => ({
  useRoute: () => ({ params: {}, query: {} }),
  useRouter: () => ({ push: vi.fn() }),
}));
vi.mock('dashboard/composables', () => ({ useTrack: vi.fn() }));
vi.mock('dashboard/composables/store', () => ({
  useMapGetter: name => {
    if (name === 'getCurrentUser') return ref({ accounts: [] });
    if (name === 'inboxes/getInbox') return ref(id => INBOXES[id] || {});
    return ref(() => ({}));
  },
  useStore: () => ({ dispatch: vi.fn(), getters: {} }),
}));
vi.mock('dashboard/composables/useTranslations', () => ({
  useTranslations: () => ({ translationContent: ref(null) }),
}));
vi.mock('dashboard/composables/useAccount', () => ({
  useAccount: () => ({ accountId: ref(1), currentAccount: ref({}) }),
}));

const CONVERSATION_ID = 1092;

const mountGroupMessage = props =>
  shallowMount(Message, {
    props: {
      id: 10,
      conversationId: CONVERSATION_ID,
      inboxId: 99,
      isGroupConversation: true,
      groupNumberIds: [1, 2, 5],
      createdAt: 1795549864,
      currentUserId: 1,
      content: 'Oi',
      ...props,
    },
    global: { mocks: { $t: key => key } },
  });

const container = wrapper => wrapper.find('.message-bubble-container');

// In a WhatsApp group every message any of the account's numbers sent is the company's: it sits
// on the right whatever number "Send as" points at, and names its number on the bubble.
describe('Message in a WhatsApp group', () => {
  const agentFromSupport = {
    messageType: 1,
    sentViaInboxId: 2,
    // MessageList camelizes the payload: the display name arrives as availableName.
    sender: {
      id: 5,
      type: 'user',
      name: 'Bruno Almeida Souza',
      availableName: 'Bruno',
    },
    senderType: 'User',
  };
  const echoFromSales = {
    messageType: 1,
    sentViaInboxId: 1,
    sender: null,
    contentAttributes: { externalEcho: true },
  };

  it.each([1, 2, null])(
    'keeps another number’s message on the right with Send as on %s',
    perspective => {
      setGroupPerspective(CONVERSATION_ID, perspective);
      expect(
        container(mountGroupMessage(agentFromSupport)).classes()
      ).toContain('justify-end');
      expect(container(mountGroupMessage(echoFromSales)).classes()).toContain(
        'justify-end'
      );
    }
  );

  it('names the number and the agent of a message sent from Chatwoot', () => {
    setGroupPerspective(CONVERSATION_ID, 1);
    const wrapper = mountGroupMessage(agentFromSupport);
    const origin = wrapper.vm.groupOrigin;

    expect(origin).toMatchObject({ inboxName: 'Suporte', agentName: 'Bruno' });
  });

  it('names only the number of a message typed on the phone', () => {
    setGroupPerspective(CONVERSATION_ID, 2);
    const origin = mountGroupMessage(echoFromSales).vm.groupOrigin;

    expect(origin).toMatchObject({ inboxName: 'Comercial', agentName: '' });
  });

  it('gives every number the thread names a color of its own', () => {
    const hiddenNumber = {
      messageType: 1,
      sentViaInboxId: 5,
      sentViaInboxName: 'Financeiro',
      sender: null,
    };
    const colors = [echoFromSales, agentFromSupport, hiddenNumber].map(
      props => mountGroupMessage(props).vm.groupOrigin.colorClass
    );

    expect(new Set(colors).size).toBe(3);
  });

  it('names a number the agent cannot see by the server name, with the WhatsApp icon', () => {
    const origin = mountGroupMessage({
      messageType: 1,
      sentViaInboxId: 5,
      sentViaInboxName: 'Financeiro',
      sender: null,
    }).vm.groupOrigin;

    expect(origin).toMatchObject({
      inboxName: 'Financeiro',
      inboxIcon: 'i-woot-whatsapp',
    });
  });

  it('names the number of a template sent to the group', () => {
    const origin = mountGroupMessage({
      ...agentFromSupport,
      messageType: 3,
    }).vm.groupOrigin;

    expect(origin).toMatchObject({ inboxName: 'Suporte', agentName: 'Bruno' });
  });

  it('names the number picked for a reply still on its way', () => {
    const origin = mountGroupMessage({
      messageType: 1,
      status: 'progress',
      sendAsInboxId: 2,
      sender: agentFromSupport.sender,
    }).vm.groupOrigin;

    expect(origin).toMatchObject({ inboxId: 2, inboxName: 'Suporte' });
  });

  it('keeps the agent and the color of a number deleted since', () => {
    const origin = mountGroupMessage({
      ...agentFromSupport,
      sentViaInboxId: 6,
      sentViaInboxName: null,
    }).vm.groupOrigin;

    expect(origin).toMatchObject({ inboxName: '', agentName: 'Bruno' });
    expect(origin.colorClass).toBeTruthy();
  });

  // Baileys stores what was typed on the phone sender-less and with no echo flag.
  it('paints a Baileys phone message as the company’s, not a bot’s', () => {
    const wrapper = mountGroupMessage({
      messageType: 1,
      sentViaInboxId: 1,
      sender: null,
      contentAttributes: { externalSenderName: 'WhatsApp' },
    });

    expect(wrapper.vm.variant).toBe('agent');
    expect(container(wrapper).classes()).toContain('justify-end');
  });

  it('keeps a participant from outside the account on the left', () => {
    setGroupPerspective(CONVERSATION_ID, 1);
    const wrapper = mountGroupMessage({
      messageType: 0,
      sender: { id: 7, type: 'contact', name: 'Carla' },
      senderType: 'Contact',
    });

    expect(container(wrapper).classes()).toContain('justify-start');
    expect(wrapper.vm.groupOrigin).toBeNull();
  });

  it('labels only what the account sent, never a participant or a private note', () => {
    const incoming = mountGroupMessage({
      messageType: 0,
      sentViaInboxId: 1,
      sender: { id: 7, type: 'contact', name: 'Carla' },
      senderType: 'Contact',
    });
    const note = mountGroupMessage({ ...agentFromSupport, private: true });

    expect(incoming.vm.groupOrigin).toBeNull();
    expect(note.vm.groupOrigin).toBeNull();
  });

  it('labels nothing outside a group', () => {
    const wrapper = mountGroupMessage({
      ...agentFromSupport,
      isGroupConversation: false,
    });

    expect(wrapper.vm.groupOrigin).toBeNull();
  });
});
