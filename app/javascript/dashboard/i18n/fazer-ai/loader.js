/**
 * fazer.ai fork translations, one language at a time.
 *
 * The runtime counterpart of ./index.js: English ships with the entry chunk, every other
 * language is downloaded with the upstream catalog of the same language (both land in the same
 * chunk, see `localeChunkName` in vite.config.ts). ./index.js keeps every language at once for
 * specs and Histoire.
 */
import { buildForkMessages } from 'shared/helpers/forkTranslations';

const localeOf = path => path.split('/')[2];

const englishFiles = import.meta.glob('./locale/en/*.json', { eager: true });
const localeFiles = import.meta.glob([
  './locale/*/*.json',
  '!./locale/en/*.json',
]);

export const englishForkMessages =
  buildForkMessages(englishFiles, localeOf).en ?? {};

const loadersByLocale = Object.entries(localeFiles).reduce(
  (byLocale, [path, load]) => {
    const locale = localeOf(path);
    byLocale[locale] = [...(byLocale[locale] ?? []), [path, load]];
    return byLocale;
  },
  {}
);

export const forkLocales = ['en', ...Object.keys(loadersByLocale)].sort();

/** The fork tree of one language, or an empty tree when the fork does not translate it. */
export const loadForkLocaleMessages = async locale => {
  const loaders = loadersByLocale[locale];
  if (!loaders) return {};

  const modules = Object.fromEntries(
    await Promise.all(loaders.map(async ([path, load]) => [path, await load()]))
  );
  return buildForkMessages(modules, localeOf)[locale] ?? {};
};
