import { flushPromises, mount } from '@vue/test-utils';
import GroupInboxesSection from '../GroupInboxesSection.vue';
import WhatsappGroupsAPI from 'dashboard/api/whatsappGroups';

vi.mock('vue-i18n', async () => {
  const actual = await vi.importActual('vue-i18n');
  return { ...actual, useI18n: () => ({ t: key => key }) };
});
vi.mock('dashboard/composables', () => ({ useAlert: vi.fn() }));
vi.mock('dashboard/api/whatsappGroups', () => ({
  default: {
    groupInboxes: vi.fn(),
    makeOwner: vi.fn(),
    hideGroup: vi.fn(),
    setInboxGroupRole: vi.fn(),
  },
}));

const membership = (name, canReply = true) => ({
  data: {
    payload: [
      {
        inbox_id: 1,
        inbox_name: name,
        role: 'hidden',
        left: false,
        can_reply: canReply,
      },
    ],
  },
});

describe('GroupInboxesSection', () => {
  it('drops the answer for a group the panel has since left', async () => {
    let answerFirst;
    WhatsappGroupsAPI.groupInboxes
      .mockImplementationOnce(
        () =>
          new Promise(resolve => {
            answerFirst = resolve;
          })
      )
      .mockResolvedValueOnce(membership('Second group inbox'));

    const wrapper = mount(GroupInboxesSection, {
      props: { contactId: 1, isAdmin: true },
      global: { stubs: { ConfirmButton: true } },
    });
    await wrapper.setProps({ contactId: 2 });
    await flushPromises();
    answerFirst(membership('First group inbox'));
    await flushPromises();

    expect(wrapper.text()).toContain('Second group inbox');
    expect(wrapper.text()).not.toContain('First group inbox');
  });

  // The same word the inbox's Groups tab uses for a group that is not shown there.
  it('labels an inbox that does not own the group as hidden', async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce(membership('Loja'));

    const wrapper = mount(GroupInboxesSection, {
      props: { contactId: 3, isAdmin: true },
      global: { stubs: { ConfirmButton: true } },
    });
    await flushPromises();

    expect(wrapper.text()).toContain('GROUP.OWNERSHIP.NOT_SHOWN');
  });

  it('sets a member inbox to reply, and makes another the owner, from its picker', async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValue(membership('Loja'));
    WhatsappGroupsAPI.setInboxGroupRole.mockResolvedValue({});
    WhatsappGroupsAPI.makeOwner.mockResolvedValue({});

    const wrapper = mount(GroupInboxesSection, {
      props: { contactId: 4, isAdmin: true },
      global: { stubs: { ConfirmButton: true } },
    });
    await flushPromises();
    const picker = wrapper.find('[data-testid="group-inbox-role"] select');

    expect(picker.findAll('option')[2].attributes('disabled')).toBeUndefined();
    await picker.setValue('reply');
    await flushPromises();
    expect(WhatsappGroupsAPI.setInboxGroupRole).toHaveBeenCalledWith(
      1,
      4,
      'reply'
    );

    await picker.setValue('owner');
    await flushPromises();
    expect(WhatsappGroupsAPI.makeOwner).toHaveBeenCalledWith(4, 1);
  });

  it('offers no reply on a provider that cannot send under the reserved id', async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValue(membership('Loja', false));

    const wrapper = mount(GroupInboxesSection, {
      props: { contactId: 4, isAdmin: true },
      global: { stubs: { ConfirmButton: true } },
    });
    await flushPromises();
    const picker = wrapper.find('[data-testid="group-inbox-role"] select');

    expect(picker.findAll('option')[2].attributes('disabled')).toBeDefined();
  });

  // The owner already sends, and hiding it is the button below the list.
  it('shows no picker on the owner row', async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValueOnce({
      data: {
        payload: [
          { inbox_id: 1, inbox_name: 'Loja', role: 'owner', left: false },
        ],
      },
    });

    const wrapper = mount(GroupInboxesSection, {
      props: { contactId: 5, isAdmin: true },
      global: { stubs: { ConfirmButton: true } },
    });
    await flushPromises();

    expect(wrapper.find('[data-testid="group-inbox-role"]').exists()).toBe(
      false
    );
  });

  // Never `hidden`: on a row that became the owner meanwhile it would hide the group.
  it('takes reply away with its own operation', async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValue({
      data: {
        payload: [
          { inbox_id: 1, inbox_name: 'Loja', role: 'reply', left: false },
        ],
      },
    });
    WhatsappGroupsAPI.setInboxGroupRole.mockResolvedValue({});

    const wrapper = mount(GroupInboxesSection, {
      props: { contactId: 6, isAdmin: true },
      global: { stubs: { ConfirmButton: true } },
    });
    await flushPromises();
    await wrapper
      .find('[data-testid="group-inbox-role"] select')
      .setValue('hidden');

    expect(WhatsappGroupsAPI.setInboxGroupRole).toHaveBeenCalledWith(
      1,
      6,
      'reply_off'
    );
  });
});
