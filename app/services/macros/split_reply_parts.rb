# The messages a macro sends to the contact go out as the parts of one reply, tagged the way the
# reply box tags a split WhatsApp reply (Whatsapp::SplitReplyOrder).
#
# A macro runs every action in one job, so its messages are posted at once. Message#send_reply
# holds an attachment's send for two seconds while text goes at once, and uploading media takes
# longer than sending text: without the tag, the text after an audio reaches the contact first.
# With it, SendReplyJob holds each text part until the earlier parts are out. On every other
# channel the tag is inert.
#
# Kept out of Macros::ExecutionService, an upstream file, so a sync only meets the call sites.
module Macros::SplitReplyParts
  SENDING_ACTIONS = %w[send_message send_attachment].freeze

  private

  # One reply per run of the macro (the service runs once per conversation). A macro that sends
  # a single message stays untagged.
  def start_split_reply(actions)
    parts = actions.count { |action| SENDING_ACTIONS.include?(action.with_indifferent_access[:action_name].to_s) }
    @split_reply = parts > 1 ? { id: SecureRandom.uuid, parts: parts, next: 0 } : nil
  end

  # A position is given when the message is built, not by the action's index: an action that
  # sends nothing (a tweet, a blob that is not the macro's) would otherwise leave a gap, and every
  # later text would wait until the ceiling for a part that never comes. `parts` stays the planned
  # count, an upper bound of every position given.
  def send_reply_part(params)
    params[:content_attributes] = { Whatsapp::SplitReplyOrder::KEY => split_reply_position } if @split_reply

    # Added reload here to ensure conversation us persistent with the latest updates
    message = Messages::MessageBuilder.new(@user, @conversation.reload, params).perform
    @split_reply[:next] += 1 if @split_reply
    message
  end

  def split_reply_position
    { 'id' => @split_reply[:id], 'part' => @split_reply[:next], 'parts' => @split_reply[:parts] }
  end
end
