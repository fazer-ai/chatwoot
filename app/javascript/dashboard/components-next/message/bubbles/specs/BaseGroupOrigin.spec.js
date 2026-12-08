import { defineComponent, ref } from 'vue';
import { mount } from '@vue/test-utils';
import BaseBubble from '../Base.vue';
import { provideMessageContext } from '../../provider.js';
import { MESSAGE_VARIANTS, ORIENTATION } from '../../constants';

vi.mock('dashboard/composables/store', () => ({
  useMapGetter: () => ref([]),
}));
vi.mock('vue-i18n', () => ({ useI18n: () => ({ t: key => key }) }));

const mountBubble = groupOrigin => {
  const Host = defineComponent({
    components: { BaseBubble },
    setup() {
      provideMessageContext({
        id: ref(1),
        variant: ref(MESSAGE_VARIANTS.AGENT),
        orientation: ref(ORIENTATION.RIGHT),
        shouldGroupWithNext: ref(true),
        contentAttributes: ref({}),
        additionalAttributes: ref({}),
        inReplyTo: ref(null),
        isCaptainMessage: ref(false),
        showingOriginal: ref(false),
        groupOrigin: ref(groupOrigin),
      });
    },
    template: '<BaseBubble>Oi</BaseBubble>',
  });
  return mount(Host, {
    global: { stubs: { QuotedProduct: true, ReferralCard: true } },
  });
};

const ORIGIN = {
  inboxId: 2,
  inboxName: 'Suporte',
  agentName: '',
  inboxIcon: 'i-woot-whatsapp',
  colorClass: 'bg-n-ruby-4 text-n-ruby-12',
};

// The number a group message went out through is read on the bubble itself, not on hover.
describe('Base bubble of a WhatsApp group message', () => {
  it('heads the bubble with the number, in its color', () => {
    const wrapper = mountBubble(ORIGIN);
    const inbox = wrapper.find('[data-testid="message-group-origin-inbox"]');

    expect(inbox.text()).toBe('Suporte');
    expect(inbox.classes()).toEqual(
      expect.arrayContaining(['bg-n-ruby-4', 'text-n-ruby-12'])
    );
    expect(
      wrapper.find('[data-testid="message-group-origin-agent"]').exists()
    ).toBe(false);
  });

  it('adds the agent who sent it from Chatwoot', () => {
    const wrapper = mountBubble({ ...ORIGIN, agentName: 'Bruno' });

    expect(
      wrapper.find('[data-testid="message-group-origin-agent"]').text()
    ).toBe('Bruno');
  });

  it('has no header outside a group', () => {
    expect(
      mountBubble(null).find('[data-testid="message-group-origin"]').exists()
    ).toBe(false);
  });
});
