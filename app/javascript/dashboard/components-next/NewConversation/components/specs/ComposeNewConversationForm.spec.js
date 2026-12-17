import { shallowMount } from '@vue/test-utils';
import { withFullI18n } from 'test-i18n';
import ComposeNewConversationForm from '../ComposeNewConversationForm.vue';

withFullI18n();

vi.mock('dashboard/composables/useCopilotReply', () => ({
  useCopilotReply: () => ({ reset: vi.fn(), isActive: { value: false } }),
}));
vi.mock('dashboard/composables/useKeyboardEvents', () => ({
  useKeyboardEvents: vi.fn(),
}));

const pdf = {
  signed_id: 'signed-pdf',
  filename: 'guide.pdf',
  content_type: 'application/pdf',
  byte_size: 1024,
  file_url: 'https://example.com/guide.pdf',
};

const mountForm = targetInbox =>
  shallowMount(ComposeNewConversationForm, {
    props: {
      targetInbox,
      formState: { message: '', attachedFiles: [] },
      contactConversationsUiFlags: { isCreating: false },
      contactsUiFlags: { isFetchingInboxes: false },
    },
  });

const attachedAfterCanned = targetInbox => {
  const wrapper = mountForm(targetInbox);
  wrapper.vm.$.setupState.attachCannedFiles({
    content: 'Segue o guia',
    files: [pdf],
  });
  return wrapper.vm.$.setupState.state.attachedFiles.map(
    file => file.blobSignedId
  );
};

// A canned response picked while starting a conversation brings its files along on the inboxes
// that can start one with an attachment (ActionButtons), the WhatsApp session providers included.
describe('ComposeNewConversationForm canned files', () => {
  it('attaches them on a WhatsApp session inbox', () => {
    expect(
      attachedAfterCanned({
        id: 1,
        channelType: 'Channel::Whatsapp',
        provider: 'baileys',
      })
    ).toEqual(['signed-pdf']);
  });

  it('leaves them out on a WhatsApp Cloud inbox, which starts with a template', () => {
    expect(
      attachedAfterCanned({
        id: 2,
        channelType: 'Channel::Whatsapp',
        provider: 'whatsapp_cloud',
      })
    ).toEqual([]);
  });
});
