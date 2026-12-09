import { withForkMessages } from './fazer-ai';
import { availableLocales } from './loader';

// Every enabled locale at once, for specs and Histoire. The app itself never imports this
// module: it ships English and downloads one other language on demand through ./loader.js,
// which also holds the list of enabled locales.
const localeFiles = import.meta.glob('./locale/*/*.json', {
  eager: true,
  import: 'default',
});

const messages = {};

Object.entries(localeFiles).forEach(([path, translations]) => {
  const locale = path.split('/')[2];
  if (!availableLocales.includes(locale)) return;
  messages[locale] = { ...messages[locale], ...translations };
});

// Upstream's bundles as shipped, before the fork overlay: what the upstream i18n spec checks.
export const upstreamMessages = messages;

export default withForkMessages(messages);
