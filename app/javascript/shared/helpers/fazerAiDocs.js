// The fork's own guides live in the Chatwoot fazer.ai section of docs.fazer.ai. Portuguese is the
// docs' default language and has no prefix, English is under /en, and any other interface language
// opens the English page.
export const FAZER_AI_DOCS_ORIGIN = 'https://docs.fazer.ai';

// One page per task: a screen links the guide for what that screen does.
export const FAZER_AI_DOCS_PATHS = {
  CHATWOOT: '/docs/chatwoot',
  WHATSAPP: '/docs/chatwoot/guides/whatsapp',
  SCHEDULED_MESSAGES: '/docs/chatwoot/guides/scheduled-messages',
  INTERNAL_CHAT: '/docs/chatwoot/guides/internal-chat',
};

export function fazerAiDocsUrl(path, locale) {
  if (
    String(locale || '')
      .toLowerCase()
      .startsWith('pt')
  ) {
    return `${FAZER_AI_DOCS_ORIGIN}${path}`;
  }
  return `${FAZER_AI_DOCS_ORIGIN}/en${path}`;
}
