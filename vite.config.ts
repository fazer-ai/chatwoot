import { defineConfig } from 'vite';
import ruby from 'vite-plugin-ruby';
import vue from '@vitejs/plugin-vue';
import { aliases, vueOptions } from './vite.shared';
import yaml from '@rollup/plugin-yaml';

// The dashboard downloads one language at a time (app/javascript/dashboard/i18n/loader.js).
// Every JSON file of a language goes into one chunk, so switching language is one request.
// fazer.ai: the fork strings of a language (i18n/fazer-ai/locale) share that chunk.
const LOCALE_FILE =
  /\/app\/javascript\/dashboard\/i18n\/(?:fazer-ai\/)?locale\/([^/]+)\/[^/]+\.json$/;

export const localeChunkName = (id: string) => {
  const match = id.match(LOCALE_FILE);
  return match ? `dashboard-locale-${match[1]}` : undefined;
};

export default defineConfig({
  plugins: [ruby(), vue(vueOptions), yaml()],
  css: {
    preprocessorOptions: {
      scss: {
        api: 'modern-compiler',
      },
    },
  },
  build: {
    rollupOptions: {
      output: {
        manualChunks: localeChunkName,
      },
    },
  },
  resolve: { alias: aliases },
});
