# Before rolling back the WhatsApp group replicas storage (#1128): every replica row gets its own text
# and file back, and the shared records go (Whatsapp::Groups::ReplicaMaterialize). Turn the replicas off
# in every account first, so no new shared record is created while it runs.
namespace :whatsapp_groups do
  desc 'Give WhatsApp group replica messages their own text and files back and remove the shared records'
  task materialize_replicas: :environment do
    count = Whatsapp::Groups::ReplicaMaterialize.new.perform
    puts "Materialized #{count} shared group messages. Remaining: #{GroupMessageContent.count}"
  end
end
