import { shallowMount } from '@vue/test-utils';
import { withFullI18n } from 'test-i18n';
import MessageBubble from '../MessageBubble.vue';

withFullI18n();

vi.mock('vue-router', () => ({ useRouter: () => ({ push: vi.fn() }) }));
vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({ getters: { 'agents/getAgentById': () => null } }),
  useMapGetter: () => ({ value: 1 }),
}));

const mountBubble = createdAt =>
  shallowMount(MessageBubble, {
    props: {
      currentUserId: 2,
      message: {
        id: 10,
        content: 'Hello team',
        created_at: createdAt,
        sender: { id: 1, name: 'John' },
      },
    },
    global: {
      directives: {
        tooltip: {
          mounted(el, { value }) {
            el.dataset.tooltip = value?.content ?? value;
          },
        },
      },
    },
  });

describe('internal chat message time', () => {
  // Feb 10 2021, 15:35:43 UTC. vitest runs with TZ=UTC.
  it.each([
    ['a unix timestamp', 1612971343],
    ['an ISO string', '2021-02-10T15:35:43Z'],
  ])('shows the full time with the seconds on hover for %s', (_, createdAt) => {
    const time = mountBubble(createdAt).find('time');

    expect(time.attributes('data-tooltip')).toMatch(
      /^Feb 10, 2021, 3:35:43\sPM$/
    );
  });
});
