import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import { useMapGetter } from 'dashboard/composables/store';
import { SHORTCUT_KEYS } from 'dashboard/components/widgets/modal/constants';
import { shortcutKeys } from 'dashboard/modules/command-bar/commands';
import {
  FAZER_AI_DOCS_PATHS,
  fazerAiDocsUrl,
} from 'shared/helpers/fazerAiDocs';

export function useHelpCommands() {
  const { t, locale } = useI18n();
  const isCustomBranded = useMapGetter('globalConfig/isACustomBrandedInstance');

  const helpCommands = computed(() => {
    const section = t('COMMAND_BAR.SECTIONS.HELP');
    return [
      ...(isCustomBranded.value
        ? []
        : [
            {
              id: 'read_docs',
              title: t('SIDEBAR_ITEMS.DOCS'),
              section,
              icon: 'i-lucide-book',
              // The same destination as the profile menu's Docs item.
              run: () =>
                window.open(
                  fazerAiDocsUrl(FAZER_AI_DOCS_PATHS.CHATWOOT, locale.value),
                  '_blank',
                  'noopener'
                ),
            },
          ]),
      {
        id: 'keyboard_shortcuts',
        title: t('COMMAND_BAR.COMMANDS.KEYBOARD_SHORTCUTS'),
        section,
        icon: 'i-lucide-keyboard',
        shortcut: shortcutKeys('$mod+Slash'),
        page: true,
      },
      ...SHORTCUT_KEYS.map(shortcut => ({
        id: `shortcut-${shortcut.label}`,
        title: t(`KEYBOARD_SHORTCUTS.TITLE.${shortcut.label}`),
        parent: 'keyboard_shortcuts',
        section,
        prefix: '?',
        searchFromRoot: false,
        shortcut: shortcut.keySet.map(shortcutKeys),
      })),
    ];
  });

  return { helpCommands };
}
