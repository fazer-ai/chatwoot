import { beforeEach, describe, it, expect, vi } from 'vitest';
import { nextTick } from 'vue';
import { shallowMount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import { buildRecurringScheduledMessagePayload } from 'dashboard/api/recurringScheduledMessages';
import ScheduledMessageModal from '../ScheduledMessageModal.vue';

const dispatch = vi.hoisted(() => vi.fn(() => Promise.resolve()));
const upload = vi.hoisted(() => ({ attachFile: null }));

vi.mock('dashboard/composables', () => ({ useAlert: vi.fn() }));
vi.mock('dashboard/composables/useFileUpload', () => ({
  useFileUpload: ({ attachFile }) => {
    upload.attachFile = attachFile;
    return { onFileUpload: vi.fn() };
  },
}));
vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({
    getters: { 'inboxes/getWhatsAppTemplates': () => [] },
    dispatch,
  }),
  useMapGetter: getter => ({
    value:
      { 'inboxes/getInbox': () => ({ channel_type: 'Channel::Whatsapp' }) }[
        getter
      ] ?? {},
  }),
}));

const slot = { template: '<div><slot /></div>' };
const PreviewsStub = {
  name: 'AttachmentPreviews',
  props: { attachments: { type: Array, required: true } },
  emits: ['update:attachments'],
  template: '<div />',
};

// What ScheduledMessages.vue hands the form for an active series
const seriesWithFile = content => ({
  id: 'recurring-7',
  recurring_scheduled_message_id: 7,
  content,
  scheduled_at: Math.floor(Date.now() / 1000) + 86400,
  recurrence_rule: { frequency: 'daily', interval: 1, end_type: 'never' },
  attachment: { id: 3, filename: 'prices.pdf', file_type: 'application/pdf' },
});

const editSeries = async content => {
  const wrapper = shallowMount(ScheduledMessageModal, {
    props: { conversationId: 1, inboxId: 1, show: false },
    global: {
      plugins: [
        createI18n({ legacy: false, missingWarn: false, fallbackWarn: false }),
      ],
      stubs: { WootModal: slot, AttachmentPreviews: PreviewsStub },
    },
  });
  await wrapper.setProps({
    show: true,
    scheduledMessage: seriesWithFile(content),
  });
  return wrapper;
};
const removeFile = async wrapper => {
  wrapper.findComponent(PreviewsStub).vm.$emit('update:attachments', []);
  await nextTick();
};
const save = async wrapper => {
  await wrapper.vm.$.setupState.submit('pending');
  if (!dispatch.mock.lastCall) return null;
  const [action, { recurringScheduledMessageId, payload }] =
    dispatch.mock.lastCall;
  expect([action, recurringScheduledMessageId]).toEqual([
    'recurringScheduledMessages/update',
    7,
  ]);
  return buildRecurringScheduledMessagePayload(payload);
};

describe('ScheduledMessageModal editing a recurring series that has a file', () => {
  beforeEach(() => vi.clearAllMocks());

  it('asks for the file to be removed when it was taken out of the form', async () => {
    const wrapper = await editSeries('Our prices');
    await removeFile(wrapper);

    expect(await save(wrapper)).toMatchObject({
      content: 'Our prices',
      remove_attachment: true,
    });
  });

  it('leaves the file alone when it stays in the form', async () => {
    const wrapper = await editSeries('Our prices');

    expect((await save(wrapper)).remove_attachment).toBeUndefined();
  });

  it('sends the new file, and no removal, when it takes the place of the old one', async () => {
    const wrapper = await editSeries('Our prices');
    await removeFile(wrapper);
    upload.attachFile({
      blob: { signed_id: 'signed-new' },
      file: { file: new File(['new'], 'new.pdf') },
    });
    await vi.waitFor(() =>
      expect(wrapper.findComponent(PreviewsStub).exists()).toBe(true)
    );

    const request = await save(wrapper);
    expect(request.get('attachment')).toBe('signed-new');
    expect(request.has('remove_attachment')).toBe(false);
  });

  it('does not save a series left with neither text nor file', async () => {
    const wrapper = await editSeries('');
    await removeFile(wrapper);

    expect(await save(wrapper)).toBeNull();
  });
});
