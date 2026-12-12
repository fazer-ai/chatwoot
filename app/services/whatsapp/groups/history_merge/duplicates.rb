# Keeps one copy of each WhatsApp message in a group's conversation once the old conversations'
# history is in it (Whatsapp::Groups::HistoryMerge). Before #1050 each inbox in the group stored its
# own copy, under the same WhatsApp id (`source_id`). Looked up within the group's one conversation,
# which belongs to one group of one account, after every old conversation was moved in, so two copies
# that came in the same run are found like any other.
#
# What WhatsApp did to the message after it was stored is settled first: a copy an agent deleted is
# the one kept, as it is, so a file or text another copy still holds does not come back. Otherwise
# the copy kept is the most complete: the one a number of the account sent, then one with a file, one
# still waiting for its history file, one a session could read (not a placeholder), an edit, an
# author, and the oldest of those alike. What another copy has and the kept one lacks is carried
# over rather than lost: its files (clearing the failed download the kept one recorded), the latest
# edit any copy stored (by the provider's `edited_at`), its text unless an edit emptied it, its
# author, and a revoke.
# Everything that pointed at a dropped copy points at the kept one: replies and reactions
# (`in_reply_to`), scheduled messages, calls, survey answers, notifications and any other table with a
# `message_id`. The dropped copies leave the advanced search index once the merge commits, since the
# index is not updated by Message callbacks.
class Whatsapp::Groups::HistoryMerge::Duplicates # rubocop:disable Metrics/ClassLength
  Repoint = Whatsapp::Groups::HistoryMerge::Repoint
  SLICE = 500

  # `source_ids` limits it to those messages, and `keep` names rows that stay whenever they are among the
  # copies of a message, taking the state of the most complete copy (the rollback of the move to replicas
  # merges its copies onto the system rows that queued work and links name).
  # `deliveries` names the delivery of some rows ({ id => key }) where the attributes cannot (copies the
  # rollback staged from replicas, whose echoes all name the same sending number).
  def initialize(conversation, source_ids: nil, keep: nil, deliveries: nil)
    @conversation = conversation
    @source_ids = source_ids
    @keep = keep
    @deliveries = deliveries || {}
  end

  # Returns { dropped copy id => kept copy id }.
  def perform
    replaced = {}
    duplicated_source_ids.each_slice(SLICE) do |source_ids|
      copies = messages.where(source_id: source_ids).to_a
      files = Attachment.where(message_id: copies.map(&:id)).group(:message_id).count
      copies_of_each(copies).each do |same|
        kept = survivor(same, files)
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
    scope = @source_ids ? messages.where(source_id: @source_ids) : messages
    scope.where.not(source_id: [nil, '']).group(:source_id).having('COUNT(*) > 1').pluck(:source_id)
  end

  # The copies of each message, apart from the copies of any other message, each with another copy.
  def copies_of_each(copies)
    @cards = Attachment.where(message_id: copies.map(&:id), file_type: :contact).index_by(&:message_id)
    copies.group_by(&:source_id).values.flat_map { |same| by_card(same) }.reject(&:one?)
  end

  # Sharing several contacts is one WhatsApp message that each inbox stored as one row per card, in
  # the order of the share, all under the message's id. So a copy is the card at the same place in
  # another inbox's delivery, never another row of the same delivery: two cards of one share can
  # carry the same phone, or one a name the other lacks, and the providers did not format either the
  # same way. A copy holding no card (a placeholder a session could not read) goes with the first
  # card, as the one it stands for, and several of one delivery go with the cards in their order. A
  # share deleted in any copy is one message, kept deleted as a whole, so no card of it comes back from
  # another inbox.
  def by_card(same)
    return [same] if same.none? { |copy| @cards.key?(copy.id) } || same.any?(&:deleted?)

    held, loose = same.partition { |copy| @cards.key?(copy.id) }
    place_loose(places_of(held), loose)
  end

  def place_loose(places, loose)
    loose.group_by { |copy| delivery(copy) }.each_value do |rows|
      rows.sort_by(&:id).each_with_index { |copy, place| (places[place] || places.first) << copy }
    end
    places
  end

  # [[the first card of each delivery], [the second], ...].
  def places_of(cards)
    cards.group_by { |copy| delivery(copy) }.values.each_with_object([]) do |rows, found|
      rows.sort_by(&:id).each_with_index { |copy, place| (found[place] ||= []) << copy }
    end
  end

  # The inbox that stored the copy: the one that delivered it (HistoryMerge names it on every
  # received message), else the number it was sent through.
  def delivery(copy) = @deliveries[copy.id] || copy.content_attributes.to_h[Whatsapp::Groups::Admission::DELIVERED_BY] || copy.sent_via_inbox_id

  # The name another copy of a card holds, for a kept card one provider stored without it.
  def carry_card_name(kept, others, changes)
    card = @cards[kept.id]
    return if card.nil? || card_name(kept)

    named = others.find { |copy| card_name(copy) }
    return if named.nil?

    card.update_columns(meta: card.meta.to_h.merge('firstName' => card_name(named))) # rubocop:disable Rails/SkipsModelValidations
    changes[:content] ||= named.content
  end

  def card_name(copy) = @cards[copy.id]&.meta.to_h['firstName'].presence

  # The row `keep` names among the copies, with the state of the most complete one (`best`): its text,
  # attributes, status, author and files. Its own quote, a revoke it recorded and a later edit it holds stay.
  def survivor(same, files)
    best = same.max_by { |copy| completeness(copy, files) }
    row = @keep && same.find { |copy| @keep.include?(copy.id) }
    return best if row.nil? || row == best

    adopt(row, best, files)
    row
  end

  # rubocop:disable Rails/SkipsModelValidations
  def adopt(row, best, files) # rubocop:disable Metrics/AbcSize
    body, attributes = adopted(row, best)
    row.update_columns(content: body.content, processed_message_content: body.processed_message_content, content_attributes: attributes,
                       status: best.status_before_type_cast, message_type: best.message_type_before_type_cast,
                       sender_type: best.sender_type, sender_id: best.sender_id, sent_via_inbox_id: best.sent_via_inbox_id)
    return unless files[best.id].to_i.positive? || best.deleted?

    Attachment.where(message_id: row.id).find_each(&:destroy!)
    Attachment.where(message_id: best.id).update_all(message_id: row.id)
    files[row.id] = files[best.id].to_i
    files[best.id] = 0
    @cards[row.id] = @cards.delete(best.id) if @cards.key?(best.id)
  end
  # rubocop:enable Rails/SkipsModelValidations

  # The text and attributes `row` takes from `best`, keeping its own quote, revoke and later edit.
  def adopted(row, best)
    own = row.content_attributes.to_h
    attributes = best.content_attributes.to_h
    attributes = attributes.merge('in_reply_to' => own['in_reply_to']) if own['in_reply_to'].present?
    attributes = attributes.merge('deleted_by_contact' => true) if own['deleted_by_contact']
    # A deletion is kept as it is (#by_card): no edit brings its text back.
    return [best, attributes] if best.deleted? || !later_edit(best, [row])

    [row.dup, attributes.merge(edit_attributes(row, best, attributes))]
  end

  REFERENCE = %w[pending_media pending_chat pending_media_inbox].freeze
  FAILED_DOWNLOAD = ['is_unsupported', 'media_unavailable', Whatsapp::Session::Inbound::MessageAttributes::HISTORY_MEDIA].freeze

  def completeness(copy, files)
    [copy.deleted?, copy.outgoing?, files[copy.id].to_i.positive?, waiting_file?(copy), !copy.content_attributes.to_h['is_unsupported'],
     edited?(copy), copy.sender_id.present?].map { |held| held ? 1 : 0 } << -copy.id
  end

  # A history file still to be fetched: its reference is good only for the inbox that was given it
  # and its drain holds this copy, so a copy whose download failed never replaces it.
  def waiting_file?(copy)
    attributes = copy.content_attributes.to_h
    attributes[Whatsapp::Session::Inbound::MessageAttributes::HISTORY_MEDIA].present? && attributes['pending_media'].present?
  end

  def edited?(copy) = copy.content_attributes.to_h['is_edited'].present?
  def edited_at(copy) = copy.content_attributes.to_h['edited_at'].to_i

  # rubocop:disable Rails/SkipsModelValidations
  def complete(kept, others, files)
    changes = author_changes(kept, others)
    attributes = kept.deleted? ? kept.content_attributes.to_h : settle_content(kept, others, files, changes)
    carry_card_name(kept, others, changes) unless kept.deleted?
    attributes = attributes.merge('deleted_by_contact' => true) if others.any? { |copy| copy.content_attributes.to_h['deleted_by_contact'] }
    changes[:content_attributes] = attributes if attributes != kept.content_attributes.to_h
    kept.update_columns(changes) if changes.any?
  end

  # True when the kept copy took another copy's files.
  def carry_files(kept, others, files)
    with_files = others.find { |copy| files[copy.id].to_i.positive? }
    return false if files[kept.id].to_i.positive? || with_files.nil?

    Attachment.where(message_id: with_files.id).update_all(message_id: kept.id)
    files[kept.id] = files[with_files.id]
    files[with_files.id] = 0
    true
  end
  # rubocop:enable Rails/SkipsModelValidations

  # What a dropped copy needs to fetch a file that has not come yet, for a kept copy with no file
  # and no reference of its own: the reference, and the inbox that was given it, the only one whose
  # session can fetch it (Message.history_media_of, Whatsapp::Session::HistoryMedia).
  def carry_file_reference(kept, others, files, attributes)
    return attributes if files[kept.id].to_i.positive? || waiting_file?(kept)

    # Only a reference still waiting: one whose download gave up keeps its descriptor without the flag.
    waiting = others.find { |copy| waiting_file?(copy) }
    return attributes if waiting.nil?

    reference = waiting.content_attributes.to_h
    inbox_id = reference['pending_media_inbox'].presence || reference[Whatsapp::Groups::Admission::DELIVERED_BY]
    # A placeholder while the file is pending, as HistoryMedia.defer marks one: the download button
    # lives on it. A card whose text reads is not one.
    attributes.except('media_unavailable', 'is_unsupported', *REFERENCE)
              .merge(reference.slice(Whatsapp::Session::Inbound::MessageAttributes::HISTORY_MEDIA, *REFERENCE))
              .merge({ 'pending_media_inbox' => inbox_id, 'is_unsupported' => !Whatsapp::Session::HistoryMedia.readable_card?(kept) }.compact_blank)
  end

  # The participant another copy names, for a received message stored without one.
  def author_changes(kept, others)
    author = others.find(&:sender_id) if kept.incoming? && kept.sender_id.nil?
    author ? { sender_type: author.sender_type, sender_id: author.sender_id } : {}
  end

  # The files, the latest edit or the text another copy has, for a copy not deleted. Puts the text in
  # `changes` and returns the content attributes.
  def settle_content(kept, others, files, changes)
    attributes = kept.content_attributes.to_h
    attributes = attributes.except(*FAILED_DOWNLOAD) if carry_files(kept, others, files)
    attributes = carry_file_reference(kept, others, files, attributes)
    edit = later_edit(kept, others)
    if edit
      changes[:content] = edit.content
      changes[:processed_message_content] = edit.processed_message_content
      return attributes.merge(edit_attributes(edit, kept, attributes))
    end
    # An edit that left it empty removed the caption: only a copy never edited takes another's text.
    texted = others.find { |copy| copy.content.present? } if kept.content.blank? && !edited?(kept)
    if texted
      changes[:content] = texted.content
      changes[:processed_message_content] = texted.processed_message_content
    end
    attributes
  end

  # The latest edit any copy stored, when another copy has it, as the live path keeps an edit
  # (BaileysHandlers::MessagesUpdate): by the provider's `edited_at`.
  def later_edit(kept, others)
    latest = others.select { |copy| edited?(copy) }.max_by { |copy| edited_at(copy) }
    latest if latest && (!edited?(kept) || edited_at(latest) > edited_at(kept))
  end

  # The text before any edit is the kept copy's when it has one.
  def edit_attributes(edit, kept, attributes)
    carried = edit.content_attributes.to_h.slice('is_edited', 'previous_content', 'edited_at')
    carried['previous_content'] = attributes['previous_content'] if edited?(kept) && attributes['previous_content'].present?
    carried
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
    unindex(ids)
  end

  # Searchkick's batch job deletes from the index each id it no longer finds in the database.
  def unindex(ids)
    return if ids.empty? || !ChatwootApp.advanced_search_allowed?

    ActiveRecord.after_all_transactions_commit do
      ids.each_slice(1000) { |slice| Searchkick::ProcessBatchJob.perform_later(class_name: 'Message', record_ids: slice.map(&:to_s)) }
    end
  end
end
