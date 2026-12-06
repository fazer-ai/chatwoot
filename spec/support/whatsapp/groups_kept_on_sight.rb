# A group's messages are kept only while it is on in at least one inbox whose number is in it
# (Whatsapp::Groups::Admission.kept?). Specs about what a group message or event does once it is
# filed, written before groups could be off, use this context to have the group turned on in the
# first inbox that sees it, which is how every group behaved before.
RSpec.shared_context 'with groups kept by the inbox that sees them first' do
  before do
    allow(Whatsapp::Groups::Admission).to receive(:new).and_wrap_original do |original, **kwargs|
      row = kwargs.fetch(:group_contact_inbox)
      if row.persisted? && !Whatsapp::Groups::Admission.kept?(row.contact)
        row.update!(group_enabled: true)
        Whatsapp::Groups::SystemInbox.row_for!(row.contact)
      end
      original.call(**kwargs)
    end
  end
end
