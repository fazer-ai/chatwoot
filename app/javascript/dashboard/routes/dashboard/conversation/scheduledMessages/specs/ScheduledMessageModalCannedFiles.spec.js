import { beforeEach, describe, it, expect, vi } from 'vitest';
import { inject, nextTick, provide, ref } from 'vue';
import { mount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import scheduledMessagesEn from 'dashboard/i18n/fazer-ai/locale/en/scheduledMessages.json';
import ScheduledMessageModal from '../ScheduledMessageModal.vue';

const alert = vi.hoisted(() => vi.fn());
const dispatch = vi.hoisted(() => vi.fn(() => Promise.resolve()));
const inbox = vi.hoisted(() => ({ current: {} }));
const chat = vi.hoisted(() => ({ attributes: {} }));

vi.mock('dashboard/composables', () => ({ useAlert: alert }));
vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({
    getters: { 'inboxes/getWhatsAppTemplates': () => [] },
    dispatch,
  }),
  useMapGetter: getter => ({
    value:
      {
        'inboxes/getInbox': () => inbox.current,
        getSelectedChat: { additional_attributes: chat.attributes },
      }[getter] ?? {},
  }),
}));

const file = (name, type, size = 1024) => ({
  signed_id: `signed-${name}`,
  filename: name,
  content_type: type,
  byte_size: size,
  file_url: `http://files.test/${name}`,
});
const pdf = file('prices.pdf', 'application/pdf');
const png = file('photo.png', 'image/png');
const zip = file('pack.zip', 'application/zip');

const EditorStub = {
  name: 'WootMessageEditor',
  props: { modelValue: { type: String, default: '' } },
  emits: ['update:modelValue', 'attachCannedFiles'],
  setup: () => ({ attachmentChannel: inject('attachmentChannel', ref(null)) }),
  template: '<div />',
};
const PreviewsStub = {
  name: 'AttachmentPreviews',
  props: { attachments: { type: Array, required: true } },
  emits: ['update:attachments'],
  template: '<div />',
};
const slot = { template: '<div><slot /></div>' };

const openModal = async (props = {}, outerChannel = null) => {
  const Opener = {
    components: { ScheduledMessageModal },
    setup() {
      const show = ref(false);
      provide('attachmentChannel', ref(outerChannel));
      return { show, props };
    },
    template:
      '<ScheduledMessageModal v-bind="props" :show="show" :conversation-id="1" :inbox-id="1" />',
  };
  const wrapper = mount(Opener, {
    shallow: true,
    global: {
      plugins: [
        createI18n({
          legacy: false,
          locale: 'en',
          messages: { en: scheduledMessagesEn },
          missingWarn: false,
        }),
      ],
      stubs: {
        ScheduledMessageModal: false,
        WootModal: slot,
        WootMessageEditor: EditorStub,
        AttachmentPreviews: PreviewsStub,
      },
    },
  });
  wrapper.vm.show = true;
  await nextTick();
  return wrapper;
};

const editor = wrapper => wrapper.findComponent(EditorStub);
const attachedNames = wrapper => {
  const previews = wrapper.findComponent(PreviewsStub);
  if (!previews.exists()) return [];
  return previews.props('attachments').map(({ resource }) => resource.filename);
};
const pickCanned = async (wrapper, files, content = 'Our prices') => {
  editor(wrapper).vm.$emit('update:modelValue', content);
  editor(wrapper).vm.$emit('attachCannedFiles', { content, files });
  await nextTick();
};
const saveDraft = async wrapper => {
  await wrapper
    .findComponent(ScheduledMessageModal)
    .vm.$.setupState.submit('draft');
  return dispatch.mock.lastCall;
};

describe('ScheduledMessageModal with a canned response that has files', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    inbox.current = { channel_type: 'Channel::Whatsapp' };
    chat.attributes = { type: 'some_type' };
  });

  it('attaches the file and saves it by its signed id, with the text', async () => {
    const wrapper = await openModal();
    await pickCanned(wrapper, [pdf]);

    expect(attachedNames(wrapper)).toEqual(['prices.pdf']);
    expect(alert).not.toHaveBeenCalled();
    const [action, { payload }] = await saveDraft(wrapper);
    expect(action).toBe('scheduledMessages/create');
    expect(payload).toMatchObject({
      content: 'Our prices',
      attachment: 'signed-prices.pdf',
    });
  });

  it('attaches the first file the channel takes and says the others stayed out', async () => {
    const wrapper = await openModal();
    await pickCanned(wrapper, [zip, pdf]);

    expect(attachedNames(wrapper)).toEqual(['prices.pdf']);
    expect(alert).toHaveBeenCalledExactlyOnceWith(
      'A scheduled message carries one file. prices.pdf was attached, and the other files of the canned response were left out.'
    );
  });

  it('keeps the file already in the form and says so', async () => {
    const wrapper = await openModal({
      initialAttachment: { resource: png, blobSignedId: png.signed_id },
    });
    await pickCanned(wrapper, []);
    await pickCanned(wrapper, [pdf]);

    expect(attachedNames(wrapper)).toEqual(['photo.png']);
    expect(alert).toHaveBeenCalledExactlyOnceWith(
      'This scheduled message already has a file. No file from the canned response was attached.'
    );
  });

  it('keeps the saved file of a scheduled message being edited until it is removed', async () => {
    const wrapper = await openModal({
      scheduledMessage: {
        id: 7,
        content: 'Hi',
        attachment: { id: 3, filename: 'saved.pdf', file_type: 'text/plain' },
      },
    });
    await pickCanned(wrapper, [pdf]);
    expect(attachedNames(wrapper)).toEqual(['saved.pdf']);
    expect(alert).toHaveBeenCalledTimes(1);

    wrapper.findComponent(PreviewsStub).vm.$emit('update:attachments', []);
    await pickCanned(wrapper, [pdf]);
    expect(attachedNames(wrapper)).toEqual(['prices.pdf']);
    expect(alert).toHaveBeenCalledTimes(1);
  });

  it('attaches nothing, in silence, without a file the channel takes', async () => {
    const wrapper = await openModal();
    await pickCanned(wrapper, []);
    await pickCanned(wrapper, [zip]);

    expect(attachedNames(wrapper)).toEqual([]);
    expect(alert).not.toHaveBeenCalled();
  });

  it('offers and attaches no file in a TikTok conversation that takes no image', async () => {
    inbox.current = { channel_type: 'Channel::Tiktok' };
    chat.attributes = { tiktok_capabilities: { image_send: false } };
    const wrapper = await openModal();
    await pickCanned(wrapper, [png]);
    expect(editor(wrapper).vm.attachmentChannel).toBeNull();
    expect(attachedNames(wrapper)).toEqual([]);

    chat.attributes = { tiktok_capabilities: { image_send: true } };
    const allowed = await openModal();
    await pickCanned(allowed, [png]);
    expect(attachedNames(allowed)).toEqual(['photo.png']);
  });

  it('shows the picker the channel of the inbox, not the one of the private note it was opened from', async () => {
    inbox.current = { channel_type: 'Channel::TwilioSms', medium: 'whatsapp' };
    const wrapper = await openModal(
      {},
      { channelType: 'Context::PrivateNote', isOnPrivateNote: true }
    );

    expect(editor(wrapper).vm.attachmentChannel).toMatchObject({
      channelType: 'Channel::TwilioSms',
      medium: 'whatsapp',
      conversationType: 'some_type',
    });
  });
});
