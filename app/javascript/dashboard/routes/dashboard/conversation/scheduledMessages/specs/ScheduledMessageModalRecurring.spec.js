import { beforeEach, describe, it, expect, vi } from 'vitest';
import { nextTick } from 'vue';
import { shallowMount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import { buildRecurringScheduledMessagePayload } from 'dashboard/api/recurringScheduledMessages';
import { buildScheduledMessagePayload } from 'dashboard/api/scheduledMessages';
import RecurrenceDropdown from '../RecurrenceDropdown.vue';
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

const openForm = async scheduledMessage => {
  const wrapper = shallowMount(ScheduledMessageModal, {
    props: { conversationId: 1, inboxId: 1, show: false },
    global: {
      plugins: [
        createI18n({ legacy: false, missingWarn: false, fallbackWarn: false }),
      ],
      stubs: { WootModal: slot, AttachmentPreviews: PreviewsStub },
    },
  });
  await wrapper.setProps({ show: true, scheduledMessage });
  return wrapper;
};
const editSeries = content => openForm(seriesWithFile(content));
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
    expect(request.attachment).toBe('signed-new');
    expect(request.remove_attachment).toBeUndefined();
  });

  it('does not save a series left with neither text nor file', async () => {
    const wrapper = await editSeries('');
    await removeFile(wrapper);

    expect(await save(wrapper)).toBeNull();
  });
});

describe('ScheduledMessageModal making a scheduled message with a file repeat', () => {
  const message = {
    id: 5,
    content: 'Our prices',
    scheduled_at: Math.floor(Date.now() / 1000) + 86400,
    attachment: {
      id: 3,
      blob_id: 'signed-prices',
      filename: 'prices.pdf',
      file_type: 'application/pdf',
    },
  };
  const repeatDaily = async wrapper => {
    wrapper.findComponent(RecurrenceDropdown).vm.$emit('update:modelValue', {
      frequency: 'daily',
      interval: 1,
      end_type: 'never',
    });
    await nextTick();
  };
  const actions = () => dispatch.mock.calls.map(([action]) => action);

  beforeEach(() => vi.clearAllMocks());

  it('creates the series with the file, then deletes the message', async () => {
    const wrapper = await openForm(message);
    await repeatDaily(wrapper);
    await wrapper.vm.$.setupState.submit('pending');

    expect(actions()).toEqual([
      'recurringScheduledMessages/create',
      'scheduledMessages/delete',
    ]);
    const request = buildRecurringScheduledMessagePayload(
      dispatch.mock.calls[0][1].payload
    );
    expect(request).toMatchObject({
      attachment: 'signed-prices',
      content: 'Our prices',
    });
  });

  it('drops the template taken out of the form when it does not repeat', async () => {
    const wrapper = await openForm({
      id: 5,
      content: 'Template text',
      scheduled_at: message.scheduled_at,
      template_params: { name: 'prices' },
    });
    wrapper.vm.$.setupState.clearTemplate();
    wrapper.vm.$.setupState.messageContent = 'Plain text';
    await wrapper.vm.$.setupState.submit('pending');

    const [action, { payload }] = dispatch.mock.lastCall;
    expect(action).toBe('scheduledMessages/update');
    expect(buildScheduledMessagePayload(payload)).toMatchObject({
      content: 'Plain text',
      template_params: null,
    });
  });

  it('creates the series without the file when it was taken out of the form', async () => {
    const wrapper = await openForm(message);
    await removeFile(wrapper);
    await repeatDaily(wrapper);
    await wrapper.vm.$.setupState.submit('pending');

    expect(dispatch.mock.calls[0][1].payload.attachment).toBeFalsy();
  });

  it('keeps the message when the series is refused', async () => {
    dispatch.mockRejectedValueOnce(new Error('refused'));
    const wrapper = await openForm(message);
    await repeatDaily(wrapper);
    await wrapper.vm.$.setupState.submit('pending');

    expect(actions()).toEqual(['recurringScheduledMessages/create']);
  });
});
