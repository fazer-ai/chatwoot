import { describe, expect, it } from 'vitest';
import { AUTOMATIONS, GROUP_TYPE_CONDITION } from './constants';

describe('automation conditions', () => {
  it('offers the group type condition on every conversation and message event', () => {
    [
      'message_created',
      'conversation_created',
      'conversation_updated',
      'conversation_opened',
      'conversation_resolved',
    ].forEach(event => {
      const condition = AUTOMATIONS[event].conditions.find(
        ({ key }) => key === 'group_type'
      );
      expect(condition).toBe(GROUP_TYPE_CONDITION);
    });
    expect(
      GROUP_TYPE_CONDITION.filterOperators.map(({ value }) => value)
    ).toEqual(['equal_to', 'not_equal_to']);
    // A rule can list both types, and the editor shows every saved one.
    expect(GROUP_TYPE_CONDITION.inputType).toBe('multi_select');
  });

  it('does not offer it on the triggers derived from those events', () => {
    ['message_edited', 'monitor_matched'].forEach(event => {
      const keys = AUTOMATIONS[event].conditions.map(({ key }) => key);
      expect(keys).not.toContain('group_type');
    });
  });
});
