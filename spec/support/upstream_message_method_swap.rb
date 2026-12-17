# Upstream's Intercom importer spec (4.21.0) swaps Message#reindex_for_search for a recorder and
# puts back what `Message.instance_method` returned. On the fork that is not Message's own method:
# ImportGuards::SilentSearchIndex is prepended over it, so the lookup finds the guard first, and
# the "restored" method is the guard's body defined on Message itself. Its `super` then has nowhere
# to go, and every later Message save in the same process raises NoMethodError.
#
# The file stays identical to upstream, so the fork puts Message's own method back after each of
# its examples instead.
def message_own_reindex_for_search
  method = Message.instance_method(:reindex_for_search)
  method = method.super_method until method.owner == Message
  method
end

MESSAGE_OWN_REINDEX_FOR_SEARCH = message_own_reindex_for_search

RSpec.configure do |config|
  config.after(file_path: %r{spec/services/data_imports/intercom/importer_spec\.rb}) do
    Message.define_method(:reindex_for_search, MESSAGE_OWN_REINDEX_FOR_SEARCH)
    Message.__send__(:private, :reindex_for_search)
  end
end
