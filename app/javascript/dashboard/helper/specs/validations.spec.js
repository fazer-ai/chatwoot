import { describe, it, expect } from 'vitest';
import {
  parseRouteFilters,
  validateAutomation,
  validateSingleFilter,
} from '../validations';

describe('validateSingleFilter', () => {
  it.each([0, false])('accepts the explicit value %s', values => {
    expect(
      validateSingleFilter({
        attribute_key: 'custom_value',
        filter_operator: 'equal_to',
        values,
      })
    ).toBeNull();
  });

  it.each([undefined, null, '', [], {}])(
    'rejects an empty value %s',
    values => {
      expect(
        validateSingleFilter({
          attribute_key: 'custom_value',
          filter_operator: 'equal_to',
          values,
        })
      ).toBe('VALUE_REQUIRED');
    }
  );

  it('still rejects zero days before', () => {
    expect(
      validateSingleFilter({
        attribute_key: 'created_at',
        filter_operator: 'days_before',
        values: 0,
      })
    ).toBe('VALUE_MUST_BE_BETWEEN_1_AND_998');
  });
});

describe('validateAutomation', () => {
  it('allows a monitor trigger without extra conditions and requires its monitor', () => {
    const rule = {
      name: 'Route refunds',
      description: 'Match refunds',
      event_name: 'monitor_matched',
      monitor_id: 7,
      conditions: [],
      actions: [{ action_name: 'resolve_conversation', action_params: [] }],
    };

    expect(validateAutomation(rule)).toEqual({});
    expect(validateAutomation({ ...rule, monitor_id: null })).toEqual({
      monitor_id: 'MONITOR_REQUIRED',
    });
    expect(
      validateAutomation({
        ...rule,
        id: 42,
        active: false,
        monitor_id: null,
        monitor_availability: 'deleted',
      })
    ).toEqual({});
  });

  it('should return no errors for a valid automation', () => {
    const validAutomation = {
      name: 'Test Automation',
      description: 'A test automation',
      event_name: 'message_created',
      conditions: [
        {
          attribute_key: 'content',
          filter_operator: 'contains',
          values: 'hello',
        },
      ],
      actions: [
        { action_name: 'send_message', action_params: ['Hello there!'] },
      ],
    };
    const errors = validateAutomation(validAutomation);
    expect(errors).toEqual({});
  });

  it('should return errors for missing basic fields', () => {
    const invalidAutomation = {
      name: '',
      description: '',
      event_name: '',
      conditions: [],
      actions: [],
    };
    const errors = validateAutomation(invalidAutomation);
    expect(errors).toHaveProperty('name');
    expect(errors).toHaveProperty('description');
    expect(errors).toHaveProperty('event_name');
  });

  it('should return errors for invalid conditions', () => {
    const automationWithInvalidConditions = {
      name: 'Test',
      description: 'Test',
      event_name: 'message_created',
      conditions: [{ attribute_key: '', filter_operator: '', values: '' }],
      actions: [{ action_name: 'send_message', action_params: ['Hello'] }],
    };
    const errors = validateAutomation(automationWithInvalidConditions);
    expect(errors).toHaveProperty('condition_0');
  });

  it('should return errors for invalid actions', () => {
    const automationWithInvalidActions = {
      name: 'Test',
      description: 'Test',
      event_name: 'message_created',
      conditions: [
        {
          attribute_key: 'content',
          filter_operator: 'contains',
          values: 'hello',
        },
      ],
      actions: [{ action_name: 'send_message', action_params: [] }],
    };
    const errors = validateAutomation(automationWithInvalidActions);
    expect(errors).toHaveProperty('action_0');
  });

  it('should not require action params for specific actions', () => {
    const automationWithNoParamAction = {
      name: 'Test',
      description: 'Test',
      event_name: 'message_created',
      conditions: [
        {
          attribute_key: 'content',
          filter_operator: 'contains',
          values: 'hello',
        },
      ],
      actions: [{ action_name: 'mute_conversation' }],
    };
    const errors = validateAutomation(automationWithNoParamAction);
    expect(errors).toEqual({});
  });

  describe('send_whatsapp_template action', () => {
    const templateAction = processedParams => ({
      action_name: 'send_whatsapp_template',
      action_params: {
        inbox_id: 1,
        content: 'Hi {{1}}',
        template_params: {
          name: 'greeting',
          language: 'en',
          processed_params: processedParams,
        },
      },
    });
    const ruleWith = action => ({
      name: 'Test',
      description: 'Test',
      event_name: 'conversation_updated',
      conditions: [
        {
          attribute_key: 'status',
          filter_operator: 'equal_to',
          values: 'open',
        },
      ],
      actions: [action],
    });

    it('accepts a template with every value filled in', () => {
      const action = templateAction({
        header: { media_url: 'https://example.com/a.png', media_name: '' },
        body: { 1: '{{contact.name}}' },
        buttons: [null, { type: 'url', parameter: 'abc' }],
      });
      expect(validateAutomation(ruleWith(action))).toEqual({});
    });

    it('rejects a template with an empty value', () => {
      const action = templateAction({ body: { 1: '' } });
      expect(validateAutomation(ruleWith(action))).toEqual({
        action_0: 'WHATSAPP_TEMPLATE_INCOMPLETE',
      });
    });
  });
});

describe('validateAutomation with an interactive list', () => {
  const list = {
    body: 'Escolha o atendimento:',
    button_text: 'Ver opções',
    items: [
      { title: 'Falar com vendas', description: 'Planos e preços' },
      { title: 'Suporte', description: '' },
    ],
  };
  const errorFor = params =>
    validateAutomation({
      name: 'Menu',
      description: 'Triagem',
      event_name: 'message_created',
      conditions: [
        {
          attribute_key: 'message_type',
          filter_operator: 'equal_to',
          values: 'incoming',
        },
      ],
      actions: [
        { action_name: 'send_interactive_list', action_params: [params] },
      ],
    }).action_0;

  it('accepts a complete list', () => {
    expect(errorFor(list)).toBeUndefined();
  });

  it.each([
    ['a blank body', { body: '  ' }],
    ['a blank button text', { button_text: '' }],
    ['no options', { items: [] }],
    [
      'an option without a title',
      { items: [{ title: ' ', description: 'x' }] },
    ],
  ])('flags %s as incomplete', (_label, overrides) => {
    expect(errorFor({ ...list, ...overrides })).toBe(
      'INTERACTIVE_LIST_INCOMPLETE'
    );
  });

  it.each([
    ['a button text over 20 characters', { button_text: 'b'.repeat(21) }],
    ['a title over 24 characters', { items: [{ title: 't'.repeat(25) }] }],
    [
      'a description over 72 characters',
      { items: [{ title: 'Suporte', description: 'd'.repeat(73) }] },
    ],
    [
      'more than 10 options',
      {
        items: Array.from({ length: 11 }, (_, i) => ({ title: `Opção ${i}` })),
      },
    ],
  ])('flags %s as over the limits', (_label, overrides) => {
    expect(errorFor({ ...list, ...overrides })).toBe(
      'INTERACTIVE_LIST_TOO_LONG'
    );
  });

  it('counts an emoji as one character, like the API', () => {
    expect(
      errorFor({ ...list, items: [{ title: `📦${'a'.repeat(23)}` }] })
    ).toBeUndefined();
  });

  it('treats a field that is not text as missing', () => {
    expect(errorFor({ ...list, button_text: 12 })).toBe(
      'INTERACTIVE_LIST_INCOMPLETE'
    );
  });

  it.each([
    ['an emoji', '📋 Opções'],
    ['a flag', 'Opções 🇧🇷'],
    ['a keycap', '1️⃣ Opções'],
    ['bold Markdown', '*Opções*'],
    ['italic Markdown', '_Opções_'],
    ['strikethrough Markdown', '~Opções~'],
    ['monospace Markdown', '`Opções`'],
  ])('flags %s in the button text, which WhatsApp refuses', (_label, text) => {
    expect(errorFor({ ...list, button_text: text })).toBe(
      'INTERACTIVE_LIST_BUTTON_TEXT_FORMAT'
    );
  });

  it('accepts an emoji and Markdown in the body', () => {
    expect(
      errorFor({ ...list, body: '📋 *Escolha* o _atendimento_:' })
    ).toBeUndefined();
  });

  it('flags titles that differ only in case', () => {
    expect(
      errorFor({
        ...list,
        items: [{ title: 'Suporte' }, { title: 'suporte ' }],
      })
    ).toBe('INTERACTIVE_LIST_DUPLICATE_TITLES');
  });
});

describe('parseRouteFilters', () => {
  const condition = {
    attribute_key: 'created_at',
    filter_operator: 'is_greater_than',
    values: '2026-09-13',
    query_operator: 'and',
  };

  it('returns the conditions for a valid list', () => {
    expect(parseRouteFilters(JSON.stringify([condition]))).toEqual([condition]);
  });

  it('accepts operators that take no value', () => {
    const presence = {
      attribute_key: 'assignee_id',
      filter_operator: 'is_present',
      values: [],
    };

    expect(parseRouteFilters(JSON.stringify([presence]))).toEqual([presence]);
  });

  it.each([
    ['undefined', undefined],
    ['empty string', ''],
    ['truncated JSON', '[{"attribute_key":"created_at'],
    ['an object', '{"attribute_key":"created_at"}'],
    ['an empty list', '[]'],
    ['a null element', '[null]'],
    ['a primitive element', '[1]'],
    ['a condition without an operator', '[{"attribute_key":"created_at"}]'],
    [
      'a condition without a value',
      '[{"attribute_key":"created_at","filter_operator":"is_greater_than"}]',
    ],
  ])('returns null for %s', (_, value) => {
    expect(parseRouteFilters(value)).toBeNull();
  });
});
