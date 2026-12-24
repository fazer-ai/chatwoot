# How a photo or video is tied to another message WhatsApp sent it with: the album it is an
# item of (`album_item`), or the standard copy it is the HD copy of (`hd_copy`). `parent_id`
# names that other message, in the same chat.
class Whatsapp::Session::Model::Association < Data.define(:kind, :parent_id)
  include Whatsapp::Session::Model::Serializable

  def hd_copy?
    kind == 'hd_copy' && parent_id.present?
  end
end
