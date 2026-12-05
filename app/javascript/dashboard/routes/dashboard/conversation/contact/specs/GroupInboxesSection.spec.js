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
  },
}));

const membership = name => ({
  data: {
    payload: [{ inbox_id: 1, inbox_name: name, role: 'hidden', left: false }],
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

  it('moves the group to a member inbox from its row', async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValue(membership('Loja'));
    WhatsappGroupsAPI.makeOwner.mockResolvedValue({});

    const wrapper = mount(GroupInboxesSection, {
      props: { contactId: 4, isAdmin: true },
      global: { stubs: { ConfirmButton: true } },
    });
    await flushPromises();
    await wrapper
      .find('[data-testid="group-inbox-make-owner"]')
      .trigger('click');
    await flushPromises();

    expect(WhatsappGroupsAPI.makeOwner).toHaveBeenCalledWith(4, 1);
  });

  // Hiding it is the button below the list.
  it('offers no move on the row that holds the conversation, nor to an agent', async () => {
    WhatsappGroupsAPI.groupInboxes.mockResolvedValue({
      data: {
        payload: [
          { inbox_id: 1, inbox_name: 'Loja', role: 'owner', left: false },
          { inbox_id: 2, inbox_name: 'Vendas', role: 'hidden', left: false },
        ],
      },
    });

    const admin = mount(GroupInboxesSection, {
      props: { contactId: 5, isAdmin: true },
      global: { stubs: { ConfirmButton: true } },
    });
    const agent = mount(GroupInboxesSection, {
      props: { contactId: 5, isAdmin: false },
      global: { stubs: { ConfirmButton: true } },
    });
    await flushPromises();

    expect(
      admin.findAll('[data-testid="group-inbox-make-owner"]')
    ).toHaveLength(1);
    expect(agent.find('[data-testid="group-inbox-make-owner"]').exists()).toBe(
      false
    );
  });
});
