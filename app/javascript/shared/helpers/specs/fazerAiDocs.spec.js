import { describe, it, expect } from 'vitest';
import { FAZER_AI_DOCS_PATHS, fazerAiDocsUrl } from '../fazerAiDocs';

describe('fazerAiDocsUrl', () => {
  it('opens Portuguese at the docs root', () => {
    expect(fazerAiDocsUrl(FAZER_AI_DOCS_PATHS.WHATSAPP, 'pt_BR')).toBe(
      'https://docs.fazer.ai/docs/chatwoot/guides/whatsapp'
    );
  });

  it('opens English under /en', () => {
    expect(fazerAiDocsUrl(FAZER_AI_DOCS_PATHS.CHATWOOT, 'en')).toBe(
      'https://docs.fazer.ai/en/docs/chatwoot'
    );
  });

  it('opens any other language in English', () => {
    expect(fazerAiDocsUrl(FAZER_AI_DOCS_PATHS.INTERNAL_CHAT, 'es')).toBe(
      'https://docs.fazer.ai/en/docs/chatwoot/guides/internal-chat'
    );
  });

  it('points each task at its own guide', () => {
    expect(FAZER_AI_DOCS_PATHS).toEqual({
      CHATWOOT: '/docs/chatwoot',
      WHATSAPP: '/docs/chatwoot/guides/whatsapp',
      SCHEDULED_MESSAGES: '/docs/chatwoot/guides/scheduled-messages',
      INTERNAL_CHAT: '/docs/chatwoot/guides/internal-chat',
    });
  });
});
