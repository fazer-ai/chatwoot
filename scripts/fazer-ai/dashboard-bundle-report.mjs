#!/usr/bin/env node
/**
 * Measures the dashboard bundle of a production build and checks where its translations live.
 *
 *   pnpm exec vite build && node scripts/fazer-ai/dashboard-bundle-report.mjs [--max-kb 4096] [--json]
 *
 * Reads public/vite/.vite/manifest.json and walks the dashboard and v3app entrypoints:
 *
 * - the static graph (the entry plus every static import, recursively) is what a browser must
 *   download before the app can render
 * - the dynamic graph adds every chunk reachable through a dynamic import
 *
 * It prints the largest JS chunk of the static and of the dynamic graph, and fails when:
 *
 * - the largest chunk of either graph is above --max-kb (raw, uncompressed bytes)
 * - the static graph carries a catalog of a language other than en
 *
 * A catalog is found by content, not by file name: for every enabled locale the script picks a
 * few ASCII strings that only that locale's JSON has (the minifier escapes non-ASCII, so an
 * ASCII sentinel survives the build byte for byte) and looks for them in the built JS.
 */
import fs from 'node:fs';
import path from 'node:path';

const ROOT = process.cwd();
const VITE_DIR = path.join(ROOT, 'public/vite');
const MANIFEST = path.join(VITE_DIR, '.vite/manifest.json');
const ENTRIES = ['entrypoints/dashboard.js', 'entrypoints/v3app.js'];
const LOCALE_DIRS = [
  'app/javascript/dashboard/i18n/locale',
  'app/javascript/dashboard/i18n/fazer-ai/locale',
  // The widget keeps one file per language. The dashboard may use its English strings only.
  'app/javascript/widget/i18n/locale',
];
const LANGUAGES_RB = 'config/initializers/languages.rb';

const args = process.argv.slice(2);
const argValue = name => {
  const index = args.indexOf(name);
  return index === -1 ? undefined : args[index + 1];
};
const maxKb = Number(argValue('--max-kb') ?? 4096);
const asJson = args.includes('--json');

const readJson = file => JSON.parse(fs.readFileSync(file, 'utf8'));
const kb = bytes => `${(bytes / 1024).toFixed(1)} KB`;

if (!fs.existsSync(MANIFEST)) {
  process.stderr.write(
    `no manifest at ${MANIFEST}: run a production build first\n`
  );
  process.exit(2);
}
const manifest = readJson(MANIFEST);

const walk = (keys, followDynamic) => {
  const seen = new Set();
  const stack = [...keys];
  while (stack.length) {
    const key = stack.pop();
    if (!seen.has(key) && manifest[key]) {
      seen.add(key);
      const chunk = manifest[key];
      stack.push(...(chunk.imports ?? []));
      if (followDynamic) stack.push(...(chunk.dynamicImports ?? []));
    }
  }
  return [...seen]
    .map(key => manifest[key].file)
    .filter(file => file.endsWith('.js'));
};

const sizeOf = file => fs.statSync(path.join(VITE_DIR, file)).size;
const largest = files =>
  files
    .map(file => ({ file, bytes: sizeOf(file) }))
    .sort((a, b) => b.bytes - a.bytes)[0];

const enabledLocales = Array.from(
  fs
    .readFileSync(path.join(ROOT, LANGUAGES_RB), 'utf8')
    .matchAll(/iso_639_1_code: '([^']+)', enabled: true/g),
  match => match[1]
);

const flatten = (tree, prefix = '') =>
  Object.entries(tree).flatMap(([key, value]) =>
    value && typeof value === 'object'
      ? flatten(value, `${prefix}${key}.`)
      : [[`${prefix}${key}`, String(value)]]
  );

// A tree keeps a language either in a folder of JSON files or in a single `<locale>.json`.
const localeFilesOf = (locale, dir) => {
  const localeDir = path.join(ROOT, dir, locale);
  if (fs.existsSync(localeDir) && fs.statSync(localeDir).isDirectory())
    return fs
      .readdirSync(localeDir)
      .filter(file => file.endsWith('.json'))
      .map(file => [file, path.join(localeDir, file)]);
  const localeFile = `${localeDir}.json`;
  return fs.existsSync(localeFile) ? [[`${locale}.json`, localeFile]] : [];
};

const catalogOf = (locale, dir) => {
  const strings = new Map();
  localeFilesOf(locale, dir).forEach(([file, filePath]) => {
    flatten(readJson(filePath)).forEach(([key, value]) =>
      strings.set(`${file.replace(`${locale}.json`, 'catalog')}:${key}`, value)
    );
  });
  return strings;
};

const englishByDir = new Map(
  LOCALE_DIRS.map(dir => [dir, catalogOf('en', dir)])
);
const allEnglishValues = new Set(
  [...englishByDir.values()].flatMap(catalog => [...catalog.values()])
);
// A sentinel is searched as a substring of the built JS, so it must not be a substring of an
// English string either: a translation that kept an older English text without its final period
// would otherwise be "found" inside the English catalog, which ships with the entry on purpose.
const englishText = [...allEnglishValues].join('\n');

// Up to three long ASCII strings that only this locale has, picked separately from each tree
// (upstream and fork), so a catalog from either tree in the entry graph is caught. Strings with
// quotes, backslashes or interpolation are skipped, since the build may escape or rewrite them.
const sentinelsOf = (locale, dir) => {
  const english = englishByDir.get(dir);
  const candidates = [...catalogOf(locale, dir).entries()]
    .filter(([key, value]) => value !== english.get(key))
    .map(([, value]) => value)
    .filter(
      value =>
        value.length >= 16 &&
        /^[\x20-\x7e]+$/.test(value) &&
        !/["'\\{}@|<>`$]/.test(value) &&
        !englishText.includes(value)
    )
    .sort((a, b) => b.length - a.length);
  return candidates.slice(0, 3);
};

const treeLabel = dir => {
  if (dir.includes('fazer-ai')) return 'fork';
  if (dir.includes('widget')) return 'widget';
  return 'upstream';
};

const staticFiles = [
  ...new Set(ENTRIES.flatMap(entry => walk([entry], false))),
];
const dynamicFiles = [
  ...new Set(ENTRIES.flatMap(entry => walk([entry], true))),
];
const staticSource = staticFiles
  .map(file => fs.readFileSync(path.join(VITE_DIR, file), 'utf8'))
  .join('\n');

const report = {
  static: { chunks: staticFiles.length, largest: largest(staticFiles) },
  dynamic: { chunks: dynamicFiles.length, largest: largest(dynamicFiles) },
  staticBytes: staticFiles.reduce((total, file) => total + sizeOf(file), 0),
  maxKb,
  localesInStaticGraph: [],
  localesWithoutSentinel: [],
};

enabledLocales
  .filter(locale => locale !== 'en')
  .forEach(locale => {
    LOCALE_DIRS.forEach(dir => {
      const label = `${locale} (${treeLabel(dir)})`;
      if (!localeFilesOf(locale, dir).length) return;
      const sentinels = sentinelsOf(locale, dir);
      if (!sentinels.length) {
        report.localesWithoutSentinel.push(label);
        return;
      }
      const found = sentinels.filter(sentinel =>
        staticSource.includes(sentinel)
      );
      if (found.length)
        report.localesInStaticGraph.push({ locale: label, found });
    });
  });

const failures = [];
if (report.static.largest.bytes > maxKb * 1024)
  failures.push(
    `largest static chunk ${report.static.largest.file} is ${kb(report.static.largest.bytes)}, above ${maxKb} KB`
  );
if (report.dynamic.largest.bytes > maxKb * 1024)
  failures.push(
    `largest dashboard chunk ${report.dynamic.largest.file} is ${kb(report.dynamic.largest.bytes)}, above ${maxKb} KB`
  );
if (report.localesInStaticGraph.length)
  failures.push(
    `the entry graph carries ${report.localesInStaticGraph.length} non-en catalogs: ${report.localesInStaticGraph
      .map(({ locale }) => locale)
      .join(', ')}`
  );
report.failures = failures;

if (asJson) {
  process.stdout.write(`${JSON.stringify(report, null, 2)}\n`);
} else {
  process.stdout.write(
    [
      `entry graph (dashboard + v3app): ${report.static.chunks} JS chunks, ${kb(report.staticBytes)}`,
      `largest chunk in the entry graph: ${report.static.largest.file} ${kb(report.static.largest.bytes)}`,
      `largest chunk of the dashboard: ${report.dynamic.largest.file} ${kb(report.dynamic.largest.bytes)}`,
      `non-en catalogs in the entry graph: ${report.localesInStaticGraph.map(({ locale }) => locale).join(', ') || 'none'}`,
      `locales with no ASCII sentinel (not checked): ${report.localesWithoutSentinel.join(', ') || 'none'}`,
      ...failures.map(failure => `FAIL: ${failure}`),
      '',
    ].join('\n')
  );
}

process.exit(failures.length ? 1 : 0);
