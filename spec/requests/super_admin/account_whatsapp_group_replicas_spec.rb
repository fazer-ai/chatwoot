require 'rails_helper'

# The WhatsApp group replicas switch (Whatsapp::Groups::Replicas) is an account setting a Super Admin
# reads and changes on the account's page, like the agent restrictions.
RSpec.describe 'Super admin account WhatsApp group replicas', type: :request do
  let(:super_admin) { create(:super_admin) }
  let(:account) { create(:account) }

  before { sign_in(super_admin, scope: :super_admin) }

  it 'offers the switch on the edit page, bound to the account form' do
    get "/super_admin/accounts/#{account.id}/edit"

    page = Nokogiri::HTML(response.body)
    check_boxes = page.css("input[name='account[whatsapp_group_replicas]'][type='checkbox']")
    expect(check_boxes.size).to eq(1)
    form_id = "edit_account_#{account.id}"
    expect(check_boxes.first['form'] == form_id || check_boxes.first.ancestors("form##{form_id}").any?).to be(true)
  end

  it 'stores the form value as a boolean, both ways' do
    patch "/super_admin/accounts/#{account.id}", params: { account: { name: account.name, whatsapp_group_replicas: '1' } }
    expect(account.reload.settings['whatsapp_group_replicas']).to be(true)

    patch "/super_admin/accounts/#{account.id}", params: { account: { name: account.name, whatsapp_group_replicas: '0' } }
    expect(account.reload.settings['whatsapp_group_replicas']).to be(false)
  end
end
