import { beforeEach, describe, it, expect, vi } from 'vitest';
import { inject, nextTick, ref } from 'vue';
import { mount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import FileUpload from 'vue-upload-component';
import scheduledMessagesEn from 'dashboard/i18n/fazer-ai/locale/en/scheduledMessages.json';
import AutomationActionScheduledMessageInput from '../AutomationActionScheduledMessageInput.vue';

const alert = vi.hoisted(() => vi.fn());
const dispatch = vi.hoisted(() => vi.fn());

vi.mock('dashboard/composables', () => ({ useAlert: alert }));
vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({
    getters: { 'inboxes/getWhatsAppTemplates': () => [] },
    dispatch,
  }),
}));

const file = (name, type) => ({
  signed_id: `signed-${name}`,
  filename: name,
  content_type: type,
  byte_size: 1024,
});
const zip = file('pack.zip', 'application/zip');
const pdf = file('prices.pdf', 'application/pdf');

const EditorStub = {
  name: 'WootMessageEditor',
  emits: ['update:modelValue', 'attachCannedFiles'],
  setup: () => ({ attachmentChannel: inject('attachmentChannel', ref(null)) }),
  template: '<div />',
};

const mountInput = (params = {}) => {
  const Rule = {
    components: { AutomationActionScheduledMessageInput },
    setup: () => ({ params: ref([{ delay_minutes: 5, ...params }]) }),
    template: '<AutomationActionScheduledMessageInput v-model="params" />',
  };
  return mount(Rule, {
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
        AutomationActionScheduledMessageInput: false,
        WootMessageEditor: EditorStub,
      },
    },
  });
};

// The editor emits both in the same tick
const pickCanned = async (wrapper, files) => {
  const editor = wrapper.findComponent(EditorStub);
  editor.vm.$emit('update:modelValue', 'Our prices');
  editor.vm.$emit('attachCannedFiles', { content: 'Our prices', files });
  await nextTick();
  await nextTick();
};

describe('AutomationActionScheduledMessageInput with a canned response', () => {
  beforeEach(() => vi.clearAllMocks());

  it('puts the text and the file in the action', async () => {
    const wrapper = mountInput();
    await pickCanned(wrapper, [pdf]);

    expect(wrapper.vm.params).toEqual([
      {
        delay_minutes: 5,
        content: 'Our prices',
        blob_id: 'signed-prices.pdf',
      },
    ]);
    expect(wrapper.text()).toContain('prices.pdf');
    expect(alert).not.toHaveBeenCalled();
  });

  it('takes the first of several files, whatever its type, and says the others stayed out', async () => {
    const wrapper = mountInput();
    await pickCanned(wrapper, [zip, pdf]);

    expect(wrapper.vm.params[0].blob_id).toBe('signed-pack.zip');
    expect(alert).toHaveBeenCalledExactlyOnceWith(
      'A scheduled message carries one file. pack.zip was attached, and the other files of the canned response were left out.'
    );
  });

  it('keeps the file the action already has and says so', async () => {
    const wrapper = mountInput({ blob_id: 42 });
    await pickCanned(wrapper, [pdf]);

    expect(wrapper.vm.params[0]).toMatchObject({
      content: 'Our prices',
      blob_id: 42,
    });
    expect(alert).toHaveBeenCalledExactlyOnceWith(
      'This scheduled message already has a file. No file from the canned response was attached.'
    );
  });

  it('keeps the file still uploading', async () => {
    let finishUpload;
    dispatch.mockReturnValue(
      new Promise(resolve => {
        finishUpload = resolve;
      })
    );
    const wrapper = mountInput();
    wrapper
      .findComponent(FileUpload)
      .vm.$emit('inputFile', { file: { name: 'manual.pdf' } });
    await pickCanned(wrapper, [pdf]);
    finishUpload('signed-manual.pdf');
    await nextTick();
    await nextTick();

    expect(wrapper.vm.params[0].blob_id).toBe('signed-manual.pdf');
    expect(wrapper.text()).toContain('manual.pdf');
    expect(alert).toHaveBeenCalledTimes(1);
  });

  it('gives the picker a channel, without which it lists no file', () => {
    const editor = mountInput().findComponent(EditorStub);

    expect(editor.vm.attachmentChannel).toEqual({
      channelType: 'Channel::WebWidget',
    });
  });

  it('inserts only the text of a canned response without files', async () => {
    const wrapper = mountInput();
    await pickCanned(wrapper, []);

    expect(wrapper.vm.params).toEqual([
      { delay_minutes: 5, content: 'Our prices' },
    ]);
    expect(alert).not.toHaveBeenCalled();
  });
});
