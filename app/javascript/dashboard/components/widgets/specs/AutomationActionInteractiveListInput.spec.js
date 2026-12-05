import { mount } from '@vue/test-utils';
import AutomationActionInteractiveListInput from '../AutomationActionInteractiveListInput.vue';

const savedList = {
  body: 'Escolha o atendimento:',
  button_text: 'Ver opções',
  items: [
    { title: 'Falar com vendas', description: 'Planos e preços' },
    { title: 'Suporte', description: '' },
  ],
};

const mountInput = (modelValue = [savedList]) =>
  mount(AutomationActionInteractiveListInput, { props: { modelValue } });

const lastEmitted = wrapper => {
  const events = wrapper.emitted('update:modelValue');
  return events[events.length - 1][0];
};

const find = (wrapper, testId) => wrapper.find(`[data-testid="${testId}"]`);
const findAll = (wrapper, testId) =>
  wrapper.findAll(`[data-testid="${testId}"]`);
// NextInput puts its attributes on both its wrapper and its <input>, so the field is found by tag.
const findInputs = (wrapper, testId) =>
  wrapper.findAll(`input[data-testid="${testId}"]`);

describe('AutomationActionInteractiveListInput', () => {
  it('shows a saved list for editing', () => {
    const wrapper = mountInput();

    expect(
      find(wrapper, 'interactive-list-body').find('textarea').element.value
    ).toBe('Escolha o atendimento:');
    expect(
      find(wrapper, 'interactive-list-button').find('input').element.value
    ).toBe('Ver opções');
    const titles = findInputs(wrapper, 'interactive-list-item-title').map(
      input => input.element.value
    );
    expect(titles).toEqual(['Falar com vendas', 'Suporte']);
  });

  it('starts a new action with one empty option', () => {
    const wrapper = mountInput([]);

    expect(findAll(wrapper, 'interactive-list-item')).toHaveLength(1);
  });

  it('emits the whole list when one option changes', async () => {
    const wrapper = mountInput();

    await findInputs(wrapper, 'interactive-list-item-description')[1].setValue(
      'Problemas de acesso'
    );

    expect(lastEmitted(wrapper)).toEqual([
      {
        ...savedList,
        items: [
          savedList.items[0],
          { title: 'Suporte', description: 'Problemas de acesso' },
        ],
      },
    ]);
  });

  it('emits the button text', async () => {
    const wrapper = mountInput();

    await find(wrapper, 'interactive-list-button')
      .find('input')
      .setValue('Opções');

    expect(lastEmitted(wrapper)[0].button_text).toBe('Opções');
  });

  it('adds and removes options', async () => {
    const wrapper = mountInput();

    await find(wrapper, 'interactive-list-add-item').trigger('click');
    expect(lastEmitted(wrapper)[0].items).toHaveLength(3);

    await wrapper.setProps({ modelValue: lastEmitted(wrapper) });
    await findAll(wrapper, 'interactive-list-item-remove')[0].trigger('click');
    expect(lastEmitted(wrapper)[0].items.map(item => item.title)).toEqual([
      'Suporte',
      '',
    ]);
  });

  it('counts an emoji as one character, like the API', () => {
    const wrapper = mountInput([
      { ...savedList, items: [{ title: `📦${'a'.repeat(23)}` }] },
    ]);

    const title = findInputs(wrapper, 'interactive-list-item-title')[0];
    expect(title.attributes('maxlength')).toBeUndefined();
    expect(wrapper.text()).toContain('24 / 24');
  });

  it('flags a field over its limit', () => {
    const wrapper = mountInput([{ ...savedList, button_text: 'b'.repeat(21) }]);

    expect(wrapper.text()).toContain('21 / 20');
  });

  it('stops offering new options at ten', () => {
    const items = Array.from({ length: 10 }, (_, index) => ({
      title: `Opção ${index + 1}`,
    }));
    const wrapper = mountInput([{ ...savedList, items }]);

    expect(
      find(wrapper, 'interactive-list-add-item').attributes('disabled')
    ).toBeDefined();
  });
});
