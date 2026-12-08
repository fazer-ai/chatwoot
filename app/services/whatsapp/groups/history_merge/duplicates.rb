# Keeps one copy of each WhatsApp message in a group's conversation once the old conversations'
# history is in it (Whatsapp::Groups::HistoryMerge). Before #1050 each inbox in the group stored its
# own copy, under the same WhatsApp id (`source_id`). Looked up within the group's one conversation,
# which belongs to one group of one account, after every old conversation was moved in, so two copies
# that came in the same run are found like any other.
#
# The copy kept is the most complete: the one a number of the account sent, then one with a file, an
# edit, an author, and the oldest of those alike. What another copy has and the kept one lacks is
# carried over (its files, its edit, its text, its author) rather than lost. Everything that pointed
# at a dropped copy points at the kept one: replies and reactions (`in_reply_to`), scheduled
# messages, calls, survey answers, notifications and any other table with a `message_id`.
class Whatsapp::Groups::HistoryMerge::Duplicates
  Repoint = Whatsapp::Groups::HistoryMerge::Repoint
  SLICE = 500

  def initialize(conversation)
    @conversation = conversation
  end

  # Returns { dropped copy id => kept copy id }.
  def perform
    replaced = {}
    duplicated_source_ids.each_slice(SLICE) do |source_ids|
      copies = messages.where(source_id: source_ids).to_a
      files = Attachment.where(message_id: copies.map(&:id)).group(:message_id).count
      copies.group_by(&:source_id).each_value do |same|
        kept = same.max_by { |copy| completeness(copy, files) }
        complete(kept, same - [kept], files)
        (same - [kept]).each { |copy| replaced[copy.id] = kept.id }
      end
    end
    repoint(replaced)
    discard(replaced.keys)
    replaced
  end

  private

  def messages = Message.where(conversation_id: @conversation.id).reorder(nil)

  def duplicated_source_ids
    messages.where.not(source_id: [nil, '']).group(:source_id).having('COUNT(*) > 1').pluck(:source_id)
  end

  def completeness(copy, files)
    [copy.outgoing? ? 1 : 0, files[copy.id].to_i.positive? ? 1 : 0, edited?(copy) ? 1 : 0, copy.sender_id ? 1 : 0, -copy.id]
  end

  def edited?(copy) = copy.content_attributes.to_h['is_edited'].present?

  # rubocop:disable Rails/SkipsModelValidations
  def complete(kept, others, files)
    carry_files(kept, others, files)
    changes = text_changes(kept, others).merge(author_changes(kept, others))
    kept.update_columns(changes) if changes.any?
  end

  def carry_files(kept, others, files)
    with_files = others.find { |copy| files[copy.id].to_i.positive? }
    return if files[kept.id].to_i.positive? || with_files.nil?

    Attachment.where(message_id: with_files.id).update_all(message_id: kept.id)
    files[with_files.id] = 0
  end
  # rubocop:enable Rails/SkipsModelValidations

  # The participant another copy names, for a received message stored without one.
  def author_changes(kept, others)
    author = others.find(&:sender_id) if kept.incoming? && kept.sender_id.nil?
    author ? { sender_type: author.sender_type, sender_id: author.sender_id } : {}
  end

  # The edit another copy received, or the text the kept one lacks.
  def text_changes(kept, others)
    edited = others.find { |copy| edited?(copy) } unless edited?(kept)
    if edited
      attributes = kept.content_attributes.to_h.merge(edited.content_attributes.to_h.slice('is_edited', 'previous_content'))
      return { content: edited.content, content_attributes: attributes }
    end
    texted = others.find { |copy| copy.content.present? } if kept.content.blank?
    texted ? { content: texted.content } : {}
  end

  def repoint(replaced)
    return if replaced.empty?

    Repoint.tables_with('message_id', except: %w[attachments]).each do |table|
      Repoint.remap(table, 'message_id', replaced, on_conflict: :drop)
    end
    %w[primary secondary].each do |actor|
      Repoint.remap('notifications', "#{actor}_actor_id", replaced, scope: "t.#{actor}_actor_type = 'Message'")
    end
    repoint_replies(replaced)
  end

  # A reply or a reaction quoting a dropped copy quotes the one kept.
  def repoint_replies(replaced)
    replaced.keys.each_slice(1000) do |ids|
      messages.where("(content_attributes#>>'{}')::jsonb->>'in_reply_to' IN (?)", ids.map(&:to_s)).find_each do |reply|
        attributes = reply.content_attributes.to_h.merge('in_reply_to' => replaced.fetch(reply.content_attributes['in_reply_to'].to_i))
        reply.update_columns(content_attributes: attributes) # rubocop:disable Rails/SkipsModelValidations
      end
    end
  end

  # What a dropped copy had is now on the kept one. One still holding a file (the kept one had its
  # own) goes through destroy, which removes the file. The rest are deleted in bulk, since a group's
  # history can hold tens of thousands of them and one destroy each takes minutes inside the deploy.
  def discard(ids)
    ids.each_slice(1000) do |slice|
      with_files = Attachment.where(message_id: slice).distinct.pluck(:message_id)
      Message.where(id: with_files).find_each(&:destroy!)
      Message.where(id: slice - with_files).delete_all
    end
  end
end
