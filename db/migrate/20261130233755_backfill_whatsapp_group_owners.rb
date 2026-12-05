# Gave every WhatsApp group with conversations an owner when groups became hidden by default.
# The model that followed turns each group on per inbox and starts with every group off, with no
# carry-over from the owner model, so there is nothing left to do here.
class BackfillWhatsappGroupOwners < ActiveRecord::Migration[8.0]
  def up; end

  def down; end
end
