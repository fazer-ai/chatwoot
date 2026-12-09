import { createI18n } from 'vue-i18n';
import { nextTick } from 'vue';
import languagesConfig from '../../../../../config/initializers/languages.rb?raw';
import {
  availableLocales,
  englishMessages,
  installLocaleLoader,
  resetLocaleLoader,
  setBootLocale,
  setLocale,
  setLocaleLoadersForTest,
} from '../loader';

const ptBrFiles = import.meta.glob('../locale/pt_BR/*.json', {
  eager: true,
  import: 'default',
});
const merge = files =>
  Object.values(files).reduce((all, tree) => ({ ...all, ...tree }), {});
const upstreamPtBr = merge(ptBrFiles);

const buildI18n = () => {
  const i18n = createI18n({
    legacy: false,
    locale: 'en',
    fallbackLocale: 'en',
    missingWarn: false,
    fallbackWarn: false,
    messages: { en: englishMessages },
  });
  installLocaleLoader(i18n);
  return i18n;
};

// CONVERSATION.404 is translated in every catalog used here, with different text in each.
describe('dashboard locale loader', () => {
  let i18n;

  beforeEach(() => {
    resetLocaleLoader();
    i18n = buildI18n();
  });

  it('knows every locale enabled in the backend', () => {
    const enabledLocales = Array.from(
      languagesConfig.matchAll(/iso_639_1_code: '([^']+)', enabled: true/g),
      match => match[1]
    );

    expect(availableLocales).toEqual(enabledLocales.sort());
  });

  it('starts with English only', () => {
    expect(i18n.global.availableLocales).toEqual(['en']);
  });

  it('downloads a language before switching to it', async () => {
    const switching = setLocale('pt_BR');

    expect(i18n.global.locale.value).toBe('en');
    await switching;

    expect(i18n.global.locale.value).toBe('pt_BR');
    expect(i18n.global.t('CONVERSATION.404')).toBe(
      upstreamPtBr.CONVERSATION['404']
    );
    expect(i18n.global.t('CONVERSATION.404')).not.toBe(
      englishMessages.CONVERSATION['404']
    );
  });

  it('keeps the last language requested when two switches overlap', async () => {
    let finishSlow;
    setLocaleLoadersForTest('aa', [
      () =>
        new Promise(resolve => {
          finishSlow = () => resolve({ CONVERSATION: { 404: 'aa text' } });
        }),
    ]);
    setLocaleLoadersForTest('bb', [
      () => Promise.resolve({ CONVERSATION: { 404: 'bb text' } }),
    ]);

    const slow = setLocale('aa');
    await setLocale('bb');
    finishSlow();
    await slow;

    expect(i18n.global.locale.value).toBe('bb');
    expect(i18n.global.t('CONVERSATION.404')).toBe('bb text');
  });

  it('downloads a language once when two switches ask for it together', async () => {
    let downloads = 0;
    setLocaleLoadersForTest('cc', [
      () => {
        downloads += 1;
        return Promise.resolve({ CONVERSATION: { 404: 'cc text' } });
      },
    ]);

    await Promise.all([setLocale('cc'), setLocale('cc')]);
    await setLocale('cc');

    expect(downloads).toBe(1);
  });

  it('falls back to English for a key the language does not have', async () => {
    await setLocale('pt_BR');
    i18n.global.mergeLocaleMessage('en', { ONLY_IN_EN: 'english text' });

    expect(i18n.global.t('ONLY_IN_EN')).toBe('english text');
  });

  it('downloads the catalog when the locale is assigned directly', async () => {
    let downloads = 0;
    setLocaleLoadersForTest('dd', [
      () => {
        downloads += 1;
        return Promise.resolve({ CONVERSATION: { 404: 'dd text' } });
      },
    ]);

    i18n.global.locale.value = 'dd';
    await nextTick();
    await vi.waitFor(() =>
      expect(i18n.global.t('CONVERSATION.404')).toBe('dd text')
    );

    expect(downloads).toBe(1);
  });

  it('ignores an empty or unknown language', async () => {
    await setLocale('');
    await setLocale('xx');

    expect(i18n.global.t('CONVERSATION.404')).toBe(
      englishMessages.CONVERSATION['404']
    );
  });

  it('stays in the current language when the download fails', async () => {
    expect(await setLocale('pt_BR')).toBe(true);
    setLocaleLoadersForTest('zz', [() => Promise.reject(new Error('offline'))]);
    vi.spyOn(console, 'error').mockImplementation(() => {});

    expect(await setLocale('zz')).toBe(false);

    expect(i18n.global.locale.value).toBe('pt_BR');
    expect(i18n.global.t('CONVERSATION.404')).toBe(
      upstreamPtBr.CONVERSATION['404']
    );
  });

  it('tries a failed language again on the next switch', async () => {
    let attempts = 0;
    setLocaleLoadersForTest('zz', [
      () => {
        attempts += 1;
        return attempts === 1
          ? Promise.reject(new Error('offline'))
          : Promise.resolve({ CONVERSATION: { 404: 'zz text' } });
      },
    ]);
    vi.spyOn(console, 'error').mockImplementation(() => {});

    await setLocale('zz');
    expect(i18n.global.locale.value).toBe('en');

    await setLocale('zz');
    expect(i18n.global.locale.value).toBe('zz');
    expect(i18n.global.t('CONVERSATION.404')).toBe('zz text');
  });

  it('does not hold the first render past the timeout', async () => {
    vi.useFakeTimers();
    setLocaleLoadersForTest('yy', [() => new Promise(() => {})]);
    let settled = false;
    setBootLocale('yy', 50).then(() => {
      settled = true;
    });

    await vi.advanceTimersByTimeAsync(49);
    expect(settled).toBe(false);
    await vi.advanceTimersByTimeAsync(2);
    expect(settled).toBe(true);
    expect(i18n.global.locale.value).toBe('en');
    vi.useRealTimers();
  });
});
