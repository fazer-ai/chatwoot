import { applyBootLocale, resetBootLocaleForTest } from './index';
import store from '../store';
import { setLocale } from 'dashboard/i18n/loader';

vi.mock('../store', () => ({
  default: {
    getters: {
      getUISettings: {},
      getCurrentUser: { id: 1 },
      'accounts/getAccount': vi.fn(),
    },
    dispatch: vi.fn(),
  },
}));

vi.mock('dashboard/i18n/loader', async importOriginal => ({
  ...(await importOriginal()),
  setLocale: vi.fn(() => Promise.resolve(true)),
}));

const accountRoute = { params: { accountId: '7' } };

describe('applyBootLocale', () => {
  beforeEach(() => {
    resetBootLocaleForTest();
    vi.clearAllMocks();
    store.getters.getUISettings = {};
    store.getters['accounts/getAccount'].mockReturnValue(undefined);
    store.dispatch.mockResolvedValue(undefined);
  });

  it("uses the user's own language without looking up the account", async () => {
    store.getters.getUISettings = { locale: 'es' };

    await applyBootLocale({ params: {} });

    expect(setLocale).toHaveBeenCalledWith('es');
    expect(store.dispatch).not.toHaveBeenCalled();
  });

  it('waits for a route with an account before applying its language', async () => {
    await applyBootLocale({ params: {} });
    expect(setLocale).not.toHaveBeenCalled();

    store.dispatch.mockImplementation(async () => {
      store.getters['accounts/getAccount'].mockReturnValue({ locale: 'pt_BR' });
    });
    await applyBootLocale(accountRoute);

    expect(store.dispatch).toHaveBeenCalledWith('accounts/get', {
      silent: true,
      accountId: 7,
    });
    expect(setLocale).toHaveBeenCalledWith('pt_BR');
  });

  it('runs only once after it applied a language', async () => {
    store.getters['accounts/getAccount'].mockReturnValue({ locale: 'pt_BR' });
    await applyBootLocale(accountRoute);
    await applyBootLocale(accountRoute);

    expect(setLocale).toHaveBeenCalledTimes(1);
  });

  it('lets navigation go on when the account lookup stalls', async () => {
    vi.useFakeTimers();
    try {
      store.dispatch.mockReturnValue(new Promise(() => {}));
      let done = false;
      applyBootLocale(accountRoute, 50).then(() => {
        done = true;
      });

      await vi.advanceTimersByTimeAsync(49);
      expect(done).toBe(false);
      await vi.advanceTimersByTimeAsync(1);
      expect(done).toBe(true);
    } finally {
      vi.useRealTimers();
    }
  });

  it('lets navigation go on when the account lookup fails', async () => {
    store.dispatch.mockRejectedValue(new Error('500'));

    await expect(applyBootLocale(accountRoute)).resolves.toBeUndefined();
    expect(setLocale).not.toHaveBeenCalled();
  });
});
