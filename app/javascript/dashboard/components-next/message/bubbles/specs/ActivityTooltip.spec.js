import { defineComponent, ref } from 'vue';
import { mount } from '@vue/test-utils';
import { useI18n } from 'vue-i18n';
import Activity from '../Activity.vue';
import { provideMessageContext } from '../../provider.js';

vi.mock('vue-i18n');

// Aug 12 2024, 09:59:49 UTC. Expectations are in UTC; vitest runs with TZ=UTC.
const CREATED_AT = 1_723_456_789;

const tooltipOf = wrapper =>
  wrapper.find('[data-tooltip]').attributes('data-tooltip');

const mountActivity = locale => {
  vi.mocked(useI18n).mockReturnValue({ locale: ref(locale) });
  const TestHost = defineComponent({
    components: { Activity },
    setup() {
      provideMessageContext({
        content: ref('Conversation was resolved by John'),
        createdAt: ref(CREATED_AT),
      });
    },
    template: '<Activity />',
  });

  return mount(TestHost, {
    global: {
      stubs: { BaseBubble: { template: '<div><slot /></div>' } },
      directives: {
        tooltip: {
          mounted(el, { value }) {
            el.dataset.tooltip = value?.content ?? value;
          },
        },
      },
    },
  });
};

describe('Activity tooltip', () => {
  it('shows the full date with the seconds, like a regular message', () => {
    expect(tooltipOf(mountActivity('en'))).toMatch(
      /^Aug 12, 2024, 9:59:49\sAM$/
    );
  });

  it('follows the dashboard language', () => {
    expect(tooltipOf(mountActivity('pt_BR'))).toBe(
      '12 de ago. de 2024, 09:59:49'
    );
  });
});
