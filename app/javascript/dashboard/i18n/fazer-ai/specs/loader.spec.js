import { createI18n } from 'vue-i18n';
import messages from 'dashboard/i18n';
import {
  englishMessages,
  installLocaleLoader,
  resetLocaleLoader,
  setLocale,
} from 'dashboard/i18n/loader';
import { forkLocales } from 'dashboard/i18n/fazer-ai/loader';

// `messages` is the eager tree (upstream plus fork, every language): what the runtime loader
// must reproduce one language at a time.
describe('fazer.ai translations in the locale loader', () => {
  let i18n;

  beforeEach(() => {
    resetLocaleLoader();
    i18n = createI18n({
      legacy: false,
      locale: 'en',
      fallbackLocale: 'en',
      missingWarn: false,
      fallbackWarn: false,
      messages: { en: englishMessages },
    });
    installLocaleLoader(i18n);
  });

  it('covers every language the fork translates', () => {
    expect(forkLocales).toEqual(['en', 'es', 'pt_BR']);
  });

  it('ships the fork strings of English with the entry', () => {
    expect(englishMessages).toEqual(messages.en);
  });

  it.each(['pt_BR', 'es'])(
    'downloads %s with the fork strings and overrides',
    async locale => {
      await setLocale(locale);

      expect(i18n.global.getLocaleMessage(locale)).toEqual(messages[locale]);
      expect(i18n.global.t('INTERNAL_CHAT.TITLE')).toBe(
        messages[locale].INTERNAL_CHAT.TITLE
      );
      expect(i18n.global.t('CONVERSATION.UNSUPPORTED_MESSAGE')).toBe(
        messages[locale].CONVERSATION.UNSUPPORTED_MESSAGE
      );
    }
  );

  it('falls back to the English fork string in a language the fork does not translate', async () => {
    await setLocale('fr');

    expect(i18n.global.getLocaleMessage('fr')).toEqual(messages.fr);
    expect(i18n.global.t('INTERNAL_CHAT.CHANNELS')).toBe(
      messages.en.INTERNAL_CHAT.CHANNELS
    );
  });
});
