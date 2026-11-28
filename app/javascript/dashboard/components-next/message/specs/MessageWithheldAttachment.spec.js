import { ref } from 'vue';
import { shallowMount } from '@vue/test-utils';
import Message from '../Message.vue';
import ImageBubble from '../bubbles/Image.vue';
import TextBubble from '../bubbles/Text/Index.vue';
import WithheldAttachmentBubble from '../bubbles/WithheldAttachment.vue';

vi.mock('vue-i18n', () => ({ useI18n: () => ({ t: key => key }) }));
vi.mock('vue-router', () => ({
  useRoute: () => ({ params: {}, query: {} }),
  useRouter: () => ({ push: vi.fn() }),
}));
vi.mock('dashboard/composables', () => ({ useTrack: vi.fn() }));
vi.mock('dashboard/composables/loadWithRetry', async () => {
  const { ref: vueRef } = await import('vue');
  return {
    useLoadWithRetry: () => ({
      isLoaded: vueRef(true),
      hasError: vueRef(false),
      loadWithRetry: vi.fn(),
    }),
  };
});
vi.mock('dashboard/composables/store', () => ({
  useMapGetter: name =>
    name === 'getCurrentUser' ? ref({ accounts: [] }) : ref(() => ({})),
  useStore: () => ({ dispatch: vi.fn(), getters: {} }),
}));
vi.mock('dashboard/composables/useTranslations', () => ({
  useTranslations: () => ({ translationContent: ref(null) }),
}));
vi.mock('dashboard/composables/useAccount', () => ({
  useAccount: () => ({ accountId: ref(1), currentAccount: ref({}) }),
}));

const mountWith = attachments =>
  shallowMount(Message, {
    props: {
      id: 1,
      messageType: 0,
      conversationId: 1,
      createdAt: 1795549864,
      currentUserId: 1,
      attachments,
      content: null,
      sender: { id: 2, type: 'contact', name: 'Contato' },
      senderType: 'Contact',
    },
    global: { mocks: { $t: key => key } },
  });

describe('Message with a withheld file', () => {
  it('shows the withheld note instead of the image', () => {
    const wrapper = mountWith([
      { id: 7, fileType: 'image', dataUrl: '', withheld: true },
    ]);

    expect(wrapper.findComponent(WithheldAttachmentBubble).exists()).toBe(true);
    expect(wrapper.findComponent(ImageBubble).exists()).toBe(false);
  });

  it('keeps the regular bubble when only some files were withheld', () => {
    const wrapper = mountWith([
      { id: 7, fileType: 'image', dataUrl: '', withheld: true },
      { id: 8, fileType: 'image', dataUrl: 'b.png' },
    ]);

    expect(wrapper.findComponent(WithheldAttachmentBubble).exists()).toBe(
      false
    );
    expect(wrapper.findComponent(TextBubble).exists()).toBe(true);
  });

  it('keeps an ordinary image in the image bubble', () => {
    const wrapper = mountWith([{ id: 8, fileType: 'image', dataUrl: 'b.png' }]);

    expect(wrapper.findComponent(ImageBubble).exists()).toBe(true);
  });
});
