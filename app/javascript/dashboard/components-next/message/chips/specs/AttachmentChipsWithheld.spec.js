import { ref } from 'vue';
import { shallowMount } from '@vue/test-utils';
import AttachmentChips from '../AttachmentChips.vue';
import ImageChip from '../Image.vue';

vi.mock('../../provider.js', () => ({
  useMessageContext: () => ({ orientation: ref('left') }),
}));

describe('AttachmentChips with a withheld file', () => {
  it('leaves the withheld file out and says one was withheld', () => {
    const wrapper = shallowMount(AttachmentChips, {
      props: {
        attachments: [
          { id: 7, fileType: 'image', dataUrl: '', withheld: true },
          { id: 8, fileType: 'image', dataUrl: 'b.png' },
        ],
      },
      global: { mocks: { $t: key => key } },
    });

    const chips = wrapper.findAllComponents(ImageChip);
    expect(chips).toHaveLength(1);
    expect(chips[0].props('attachment').id).toBe(8);
    expect(wrapper.find('[data-attachment-chips="withheld"]').exists()).toBe(
      true
    );
  });

  it('says nothing when no file was withheld', () => {
    const wrapper = shallowMount(AttachmentChips, {
      props: { attachments: [{ id: 8, fileType: 'image', dataUrl: 'b.png' }] },
      global: { mocks: { $t: key => key } },
    });

    expect(wrapper.find('[data-attachment-chips="withheld"]').exists()).toBe(
      false
    );
  });
});
