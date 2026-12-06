import { ref } from 'vue';
import { useMapGetter, useStoreGetters } from 'dashboard/composables/store';
import useAutomationValues from '../useAutomationValues';

vi.mock('dashboard/composables/store');
vi.mock('vue-i18n', () => ({ useI18n: () => ({ t: key => key }) }));

const REAL = { id: 1, name: 'Vendas' };
const SYSTEM = {
  id: 99,
  name: 'Grupos do WhatsApp',
  whatsapp_groups_system: true,
};

describe('useAutomationValues', () => {
  beforeEach(() => {
    const getters = {
      'inboxes/getInboxes': ref([REAL]),
      'inboxes/getInboxesWithSystem': ref([REAL, SYSTEM]),
    };
    useMapGetter.mockImplementation(name => getters[name] || ref([]));
    useStoreGetters.mockReturnValue({ 'attributes/getAttributes': ref([]) });
  });

  it('[B13] offers the hidden WhatsApp groups inbox in the inbox condition, and nowhere else', () => {
    const { getConditionDropdownValues, inboxes } = useAutomationValues();

    expect(getConditionDropdownValues('inbox_id').map(({ id }) => id)).toEqual([
      1, 99,
    ]);
    expect(inboxes.value).toEqual([REAL]);
  });
});
