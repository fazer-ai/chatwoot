require 'rails_helper'
require Rails.root.join('db/migrate/20261205231846_record_whatsapp_groups_v3_before_upgrade.rb')

# Whether the installation ran WhatsApp groups v3 before this upgrade, told apart by the v3 migration
# being applied already when this one runs (#1097).
RSpec.describe RecordWhatsappGroupsV3BeforeUpgrade do
  let(:recorded) { InstallationConfig.exists?(name: Whatsapp::Groups::UpgradeRestore::V3_BEFORE_UPGRADE) }

  def migrate_up = ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) }

  it 'records an installation that ran v3 (.178, .157), also when it went back to .177.1 or .156.1' do
    migrate_up

    expect(recorded).to be(true)
  end

  it 'records nothing on an installation upgrading straight from before v3' do
    ActiveRecord::Base.connection.execute("DELETE FROM schema_migrations WHERE version = '#{described_class::V3_MIGRATION}'")

    migrate_up

    expect(recorded).to be(false)
  end
end
