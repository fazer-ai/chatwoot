import { watch } from 'vue';
import { deepMerge } from 'shared/helpers/forkTranslations';
import { englishForkMessages, loadForkLocaleMessages } from './fazer-ai/loader';

// English ships with the entry chunk: it is the fallback for every other language, and the
// language of every session that has not picked one.
const englishFiles = import.meta.glob('./locale/en/*.json', {
  eager: true,
  import: 'default',
});

// One line per dashboard locale enabled in config/initializers/languages.rb, except en.
// A locale enabled there but missing here renders in English until its line is added.
// Each language becomes its own chunk (see `localeChunkName` in vite.config.ts), downloaded
// only when a user picks it.
const localeFiles = import.meta.glob(
  [
    './locale/ar/*.json',
    './locale/bg/*.json',
    './locale/ca/*.json',
    './locale/cs/*.json',
    './locale/da/*.json',
    './locale/de/*.json',
    './locale/el/*.json',
    './locale/es/*.json',
    './locale/et/*.json',
    './locale/fa/*.json',
    './locale/fi/*.json',
    './locale/fr/*.json',
    './locale/he/*.json',
    './locale/hr/*.json',
    './locale/hu/*.json',
    './locale/id/*.json',
    './locale/is/*.json',
    './locale/it/*.json',
    './locale/ja/*.json',
    './locale/ko/*.json',
    './locale/lt/*.json',
    './locale/lv/*.json',
    './locale/ml/*.json',
    './locale/nl/*.json',
    './locale/no/*.json',
    './locale/pl/*.json',
    './locale/pt/*.json',
    './locale/pt_BR/*.json',
    './locale/ro/*.json',
    './locale/ru/*.json',
    './locale/sk/*.json',
    './locale/sl/*.json',
    './locale/sr/*.json',
    './locale/sv/*.json',
    './locale/ta/*.json',
    './locale/th/*.json',
    './locale/tr/*.json',
    './locale/uk/*.json',
    './locale/uz/*.json',
    './locale/vi/*.json',
    './locale/zh_CN/*.json',
    './locale/zh_TW/*.json',
  ],
  { import: 'default' }
);

const localeOf = filePath => filePath.split('/')[2];

// Every JSON file of a locale merged into one tree, keyed by top-level namespace.
export const mergeLocaleFiles = translationsList =>
  translationsList.reduce(
    (merged, translations) => ({ ...merged, ...translations }),
    {}
  );

// fazer.ai: the fork strings are deep merged on top of upstream's, per language.
export const englishMessages = deepMerge(
  mergeLocaleFiles(Object.values(englishFiles)),
  englishForkMessages
);

const loadersByLocale = Object.entries(localeFiles).reduce(
  (byLocale, [filePath, load]) => {
    const locale = localeOf(filePath);
    byLocale[locale] = [...(byLocale[locale] ?? []), load];
    return byLocale;
  },
  {}
);

export const availableLocales = ['en', ...Object.keys(loadersByLocale)].sort();

let i18nInstance = null;
let requestedLocale = null;
const loaded = new Set(['en']);
const pending = new Map();

const readLocale = i18n =>
  typeof i18n.global.locale === 'string'
    ? i18n.global.locale
    : i18n.global.locale.value;

const writeLocale = (i18n, locale) => {
  if (typeof i18n.global.locale === 'string') {
    i18n.global.locale = locale;
  } else {
    i18n.global.locale.value = locale;
  }
};

/**
 * Downloads a language's catalog and registers it in the i18n instance. Resolves to true once
 * the language is usable: en, a language already downloaded, or a code with no catalog (vue-i18n
 * renders it in English, as before). Resolves to false when the download fails. The failure is
 * logged and the next call tries again.
 */
export const loadLocaleMessages = locale => {
  if (!locale || loaded.has(locale) || !loadersByLocale[locale]) {
    return Promise.resolve(true);
  }
  if (pending.has(locale)) return pending.get(locale);

  const request = Promise.all([
    Promise.all(loadersByLocale[locale].map(load => load())),
    loadForkLocaleMessages(locale),
  ])
    .then(([translationsList, forkTranslations]) => {
      i18nInstance.global.setLocaleMessage(
        locale,
        deepMerge(mergeLocaleFiles(translationsList), forkTranslations)
      );
      loaded.add(locale);
      return true;
    })
    .catch(error => {
      // eslint-disable-next-line no-console
      console.error(`Could not load the ${locale} translations`, error);
      return false;
    })
    .finally(() => pending.delete(locale));

  pending.set(locale, request);
  return request;
};

/**
 * Switches the app language after its catalog is in, so the screen goes from the old language
 * straight to the new one, without English in between. When the download fails the screen stays
 * in the current language and the promise resolves to false. Nothing to switch to resolves to true. When two switches overlap, the last
 * one requested wins.
 */
export const setLocale = async locale => {
  if (!locale) return true;
  requestedLocale = locale;
  const usable = await loadLocaleMessages(locale);
  if (!usable) return false;
  if (requestedLocale === locale) writeLocale(i18nInstance, locale);
  return true;
};

// How long boot waits for a catalog before rendering in English. A download that arrives later
// still switches the screen to the requested language.
export const BOOT_LOCALE_TIMEOUT_MS = 10000;

/** `setLocale` for boot paths: never holds the first render longer than the timeout. */
export const withBootTimeout = (promise, timeoutMs = BOOT_LOCALE_TIMEOUT_MS) =>
  Promise.race([
    promise,
    new Promise(resolve => {
      setTimeout(resolve, timeoutMs);
    }),
  ]);

export const setBootLocale = (locale, timeoutMs = BOOT_LOCALE_TIMEOUT_MS) =>
  withBootTimeout(setLocale(locale), timeoutMs);

/**
 * Wires the loader to the app's i18n instance. Anything that still assigns the locale directly
 * gets its catalog downloaded too, with English showing until it arrives.
 */
export const installLocaleLoader = i18n => {
  i18nInstance = i18n;
  watch(
    () => readLocale(i18n),
    locale => {
      loadLocaleMessages(locale);
    }
  );
};

// Test helpers: replace the download of a language, and forget every downloaded catalog.
export const setLocaleLoadersForTest = (locale, loaders) => {
  loadersByLocale[locale] = loaders;
};

export const resetLocaleLoader = () => {
  i18nInstance = null;
  requestedLocale = null;
  loaded.clear();
  loaded.add('en');
  pending.clear();
};
