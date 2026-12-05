import { defineComponent, ref } from 'vue';
import { mount } from '@vue/test-utils';
import FormBubble from '../Form.vue';
import { provideMessageContext } from '../../provider.js';
import { CONTENT_TYPES } from '../../constants.js';

vi.mock('dashboard/composables/useInbox', () => ({
  useInbox: () => ({ isAWebWidgetInbox: ref(false) }),
}));

const listAttributes = {
  buttonText: 'Ver opções',
  items: [
    {
      title: 'Falar com vendas',
      value: 'Falar com vendas',
      description: 'Planos e preços',
    },
    { title: 'Suporte', value: 'Suporte' },
  ],
};

const mountBubble = contentAttributes => {
  const TestHost = defineComponent({
    components: { FormBubble },
    setup() {
      provideMessageContext({
        content: ref('Escolha o atendimento:'),
        contentType: ref(CONTENT_TYPES.INPUT_SELECT),
        contentAttributes: ref(contentAttributes),
      });
    },
    template: '<FormBubble />',
  });
  return mount(TestHost, {
    global: { stubs: { BaseBubble: { template: '<div><slot /></div>' } } },
  });
};

const find = (wrapper, testId) => wrapper.find(`[data-testid="${testId}"]`);

describe('Form bubble', () => {
  it('shows the button and the options an interactive list offered', () => {
    const wrapper = mountBubble(listAttributes);

    expect(find(wrapper, 'offered-list-button').text()).toBe('Ver opções');
    const items = wrapper.findAll('[data-testid="offered-list-item"]');
    expect(items.map(item => item.text())).toEqual([
      'Falar com vendasPlanos e preços',
      'Suporte',
    ]);
  });

  it('keeps showing the options after the contact answered', () => {
    const wrapper = mountBubble({
      ...listAttributes,
      submittedValues: [{ title: 'Suporte', value: 'Suporte' }],
    });

    expect(wrapper.findAll('[data-testid="offered-list-item"]')).toHaveLength(
      2
    );
  });

  it('does not show a list for a select without a button text', () => {
    const wrapper = mountBubble({ items: listAttributes.items });

    expect(find(wrapper, 'offered-list').exists()).toBe(false);
  });
});
