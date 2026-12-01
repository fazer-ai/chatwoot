# Groups are hidden until an inbox owns them (Whatsapp::Groups::Admission). Specs about what a
# group message or event does once it is filed, written before groups could be hidden, use
# this context to have the first inbox that sees a group own it, which is how every group
# behaved before.
RSpec.shared_context 'with groups owned by the inbox that sees them first' do
  before do
    allow(Whatsapp::Groups::Admission).to receive(:new).and_wrap_original do |original, **kwargs|
      row = kwargs.fetch(:group_contact_inbox)
      row.update!(group_role: :owner) unless ContactInbox.group_owner.exists?(contact_id: row.contact_id)
      original.call(**kwargs)
    end
  end
end
