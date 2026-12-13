require 'rails_helper'

# An install back from .177.1 or .156.1 can hold two rows of a group in the system inbox (#1097): the
# group's own, addressed by the group id, and one with a generated source id. Bug (#1160): the row was
# looked up with no order, so the database could hand back the generated one, and giving it the group
# id collided with the group's own row, which failed the group in the upgrade restore.
describe Whatsapp::Groups::SystemInbox do
  include_context 'with a group in two inboxes'

  let(:system_inbox) { described_class.for!(account) }

  def group_row = create(:contact_inbox, contact: group_contact, inbox: system_inbox, source_id: '120363000000000009')
  def stray_row = create(:contact_inbox, contact: group_contact, inbox: system_inbox, source_id: SecureRandom.uuid)

  { 'the generated row is the older' => %i[stray_row group_row], 'the generated row is the newer' => %i[group_row stray_row] }
    .each do |order, builders|
    context "when #{order}" do
      let!(:rows) { builders.index_with { |builder| send(builder) } }

      it 'reads the group row' do
        expect(described_class.row_for(group_contact)).to eq(rows[:group_row])
      end

      it 'keeps the group row and leaves the generated one as it was' do
        expect(described_class.row_for!(group_contact)).to eq(rows[:group_row])
        expect(rows[:stray_row].reload.source_id).not_to eq('120363000000000009')
      end
    end
  end

  # Another process creating the row between the read and the insert aborts only the insert: the caller's
  # transaction (the upgrade restore's) goes on and reads the row that process created.
  it 'reads the row another process created first without aborting the open transaction' do
    created = group_row
    reads = 0
    allow(described_class).to receive(:group_row).and_wrap_original do |original, *args|
      (reads += 1) == 1 ? nil : original.call(*args)
    end

    ActiveRecord::Base.transaction(requires_new: true) do
      expect(described_class.row_for!(group_contact)).to eq(created)
      expect(ContactInbox.where(inbox: system_inbox).count).to eq(1)
    end
  end

  # With no row addressing the group the oldest is read, whatever order the database hands them back in:
  # here it hands back the newest first.
  it 'reads the oldest of two rows that address no group' do
    older = stray_row
    stray_row
    allow(ContactInbox).to receive(:where).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs).reorder(id: :desc)
    end

    expect(described_class.row_for(group_contact)).to eq(older)
  end

  # A row that already addresses the group, server included, is the group's as it is: not rewritten.
  it 'keeps a group row whose source id carries the server' do
    with_server = ['120363000000000009', 'g.us'].join('@')
    row = create(:contact_inbox, contact: group_contact, inbox: system_inbox, source_id: with_server)

    expect(described_class.row_for!(group_contact)).to eq(row)
    expect(row.reload.source_id).to eq(with_server)
  end

  it 'gives the group id to a generated row when it is the group only row there' do
    row = stray_row

    expect(described_class.row_for!(group_contact)).to eq(row)
    expect(row.reload.source_id).to eq('120363000000000009')
  end
end
