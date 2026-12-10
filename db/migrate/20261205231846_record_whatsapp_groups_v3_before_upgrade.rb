# Records whether this installation already ran WhatsApp groups v3 (AddWhatsappGroupsSystemInbox,
# the Pro .178 and the Community .157) before this upgrade, for Whatsapp::Groups::UpgradeRestore
# (#1097). That migration stays applied on an installation that went back to .177.1 or .156.1.
#
# Its version is just below AddWhatsappGroupsSystemInbox's on purpose: an installation upgrading
# straight from before v3 runs this one first, while that one is still pending, and records nothing.
# One that ran v3 already has that one, and gets the record. An administrator there chose where each
# group is on, and the restore keeps that choice.
class RecordWhatsappGroupsV3BeforeUpgrade < ActiveRecord::Migration[8.0]
  V3_MIGRATION = '20261205231847'.freeze

  def up
    return unless select_value("SELECT 1 FROM schema_migrations WHERE version = #{connection.quote(V3_MIGRATION)}")

    InstallationConfig.reset_column_information
    InstallationConfig.find_or_create_by!(name: Whatsapp::Groups::UpgradeRestore::V3_BEFORE_UPGRADE) { |config| config.value = true }
  end

  def down; end
end
