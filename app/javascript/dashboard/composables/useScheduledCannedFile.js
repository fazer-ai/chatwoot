import { useI18n } from 'vue-i18n';
import { useAlert } from 'dashboard/composables';

/**
 * A scheduled message carries one file, and a canned response may bring several. Picks the one
 * that goes with the message and tells the person about the files that stay out.
 */
export const useScheduledCannedFile = () => {
  const { t } = useI18n();

  /**
   * @param {Object} options
   * @param {Array} options.files - Files of the canned response that can be sent, in order
   * @param {Array} [options.blockedFiles] - Files of the canned response the channel refuses
   * @param {boolean} options.hasFile - Whether the scheduled message already has a file
   * @returns {Object|null} The file to attach
   */
  const pickCannedFile = ({ files, blockedFiles = [], hasFile }) => {
    if (!files.length) return null;

    if (hasFile) {
      useAlert(t('SCHEDULED_MESSAGES.CANNED_FILES.ALREADY_HAS_FILE'));
      return null;
    }

    const [file] = files;
    if (files.length + blockedFiles.length > 1) {
      useAlert(
        t('SCHEDULED_MESSAGES.CANNED_FILES.ONLY_ONE_FILE', {
          fileName: file.filename,
        })
      );
    }
    return file;
  };

  return { pickCannedFile };
};
