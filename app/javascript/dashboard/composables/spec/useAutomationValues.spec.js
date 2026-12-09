import { ref } from 'vue';
import { useMapGetter, useStoreGetters } from 'dashboard/composables/store';
import useAutomationValues from '../useAutomationValues';

vi.mock('dashboard/composables/store');
vi.mock('vue-i18n', () => ({ useI18n: () => ({ t: key => key }) }));

const REAL = { id: 1, name: 'Vendas' };

describe('useAutomationValues', () => {
  beforeEach(() => {
    const getters = {
      'inboxes/getInboxes': ref([REAL]),
    };
    useMapGetter.mockImplementation(name => getters[name] || ref([]));
    useStoreGetters.mockReturnValue({ 'attributes/getAttributes': ref([]) });
  });

  it('offers only the real inboxes in the inbox condition, never the hidden WhatsApp groups inbox (#1091)', () => {
    const { getConditionDropdownValues, inboxes } = useAutomationValues();

    expect(getConditionDropdownValues('inbox_id').map(({ id }) => id)).toEqual([
      1,
    ]);
    expect(inboxes.value).toEqual([REAL]);
  });

  // Automations offer conversation and contact attributes only (#1049).
  it('offers the built-in group type values even when a company attribute has the key', () => {
    useStoreGetters.mockReturnValue({
      'attributes/getAttributes': ref([
        {
          attribute_key: 'group_type',
          attribute_model: 'company_attribute',
          attribute_display_type: 'list',
          attribute_values: ['a', 'b'],
        },
      ]),
    });
    const { getConditionDropdownValues } = useAutomationValues();

    expect(
      getConditionDropdownValues('group_type').map(({ id }) => id)
    ).toEqual(['individual', 'group']);
  });
});
