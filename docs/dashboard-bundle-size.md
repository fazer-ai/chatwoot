# Dashboard bundle size

The dashboard and the login pages (`v3app`) share one entry graph: the JS a browser downloads before the app renders. Every release renames these chunks, so every browser downloads them again on its first visit after a deploy.

## Translations

The dashboard ships English only. Every other language is a chunk of its own (`dashboard-locale-<code>-<hash>.js`), with the upstream catalog and the fork strings of that language, downloaded by `app/javascript/dashboard/i18n/loader.js` when a session uses it.

- Boot: `entrypoints/dashboard.js` and `entrypoints/v3app.js` download the server-resolved locale (`window.chatwootConfig.selectedLocale`) before mounting. The router downloads the user's locale (`ui_settings.locale`), else the account's, before the first route renders. Both waits are capped at 10 s, after which the app renders in English and switches when the download lands.
- Switching language: call `setLocale` from the loader, never assign `i18n.locale` directly. `setLocale` waits for the catalog, so the screen goes from the old language to the new one without English in between, and keeps the current language when the download fails. A direct assignment still works, but shows English until the catalog arrives.
- Adding a language: one line in the `localeFiles` glob of the loader, matching `config/initializers/languages.rb` (a spec checks both lists). Fork strings of a new language are picked up from `dashboard/i18n/fazer-ai/locale/<code>/` with no code change.
- `dashboard/i18n/index.js` still holds every language at once, for specs and Histoire. The app never imports it.

Before this change (v4.20.3-fazer-ai.158) every enabled language shipped in the entry graph: a 19 MB chunk, 5.6 MB gzipped, of which a pt_BR session reads under 4%.

## Measuring

```bash
pnpm exec vite build
node scripts/fazer-ai/dashboard-bundle-report.mjs --max-kb 5120
```

The report prints the total of the entry graph, its largest chunk, the largest chunk reachable from the dashboard, and the non-en catalogs it found in the entry graph (by content, not file name). It exits 1 when a chunk is above the limit or a non-en catalog reaches the entry graph.

The `fazer.ai dashboard bundle size` workflow runs it on every PR that touches the frontend and on every tag, and writes the report to the job summary. Raise the limit in the workflow only with the reason in the PR.
