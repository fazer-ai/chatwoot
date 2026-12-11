require 'rails_helper'

# What moving a group's old conversations into its one conversation keeps (#1083): the most complete
# copy of each message, everything that pointed at a copy or a conversation that goes, the handling,
# and a merge that stops whole rather than half done.
RSpec.describe Whatsapp::Groups::HistoryMerge do
  include_context 'with a group in two inboxes'
  include_context 'with groups filed as the system inbox release did'

  let(:agent) { create(:user, account: account, role: :agent) }
  let(:participant) { create(:contact, account: account, phone_number: '+5511988887777') }
  let!(:first_thread) { thread_in(first_row, last_activity_at: 2.days.ago) }
  let!(:second_thread) { thread_in(second_row, last_activity_at: 1.day.ago) }

  before do
    create(:inbox_member, user: agent, inbox: first_inbox)
    Whatsapp::Groups::Enable.new(contact_inbox: first_row).perform
  end

  def merge = described_class.new(group_contact).perform
  def group_thread = Conversation.where(contact_id: group_contact.id, inbox_id: system_row.inbox_id).group_type_group.sole

  def message_in(conversation, **attrs)
    create(:message, account: account, inbox: conversation.inbox, conversation: conversation, **attrs)
  end

  describe 'copies of one WhatsApp message' do
    it 'keeps the file and the caption a dropped copy had when the copy kept has neither' do
      sent = message_in(first_thread, source_id: 'PIC', message_type: :outgoing, sender: nil, content: nil)
      create(:message, :with_attachment, account: account, inbox: second_inbox, conversation: second_thread, source_id: 'PIC',
                                         sender: participant, content: 'legenda')

      merge

      kept = Message.where(source_id: 'PIC').sole
      expect([kept.id, kept.content]).to eq([sent.id, 'legenda'])
      expect(kept.attachments.sole.file).to be_attached
    end

    it 'names the author another copy names when the copy kept was stored without one' do
      edited = message_in(first_thread, source_id: 'WHO', content: 'nova', content_attributes: { is_edited: true })
      edited.update_columns(sender_type: nil, sender_id: nil) # rubocop:disable Rails/SkipsModelValidations
      message_in(second_thread, source_id: 'WHO', sender: participant, content: 'velha')

      merge

      expect(Message.where(source_id: 'WHO').sole).to have_attributes(id: edited.id, sender: participant)
    end

    it 'keeps the copy the account sent, with the edit another copy received' do
      message_in(first_thread, source_id: 'EDIT', sender: participant, content: 'versão nova',
                               content_attributes: { is_edited: true, previous_content: 'versão velha' })
      sent = message_in(second_thread, source_id: 'EDIT', message_type: :outgoing, sender: nil, content: 'versão velha')

      merge

      kept = Message.where(source_id: 'EDIT').sole
      expect(kept.id).to eq(sent.id)
      expect([kept.content, kept.content_attributes['is_edited'], kept.content_attributes['previous_content']])
        .to eq(['versão nova', true, 'versão velha'])
    end

    it 'keeps a copy an agent deleted deleted, without the file another copy had' do
      deleted = message_in(first_thread, source_id: 'GONE', sender: participant, content: 'Mensagem apagada', content_attributes: { deleted: true })
      create(:message, :with_attachment, account: account, inbox: second_inbox, conversation: second_thread, source_id: 'GONE',
                                         message_type: :outgoing, sender: nil, content: 'segredo')

      merge

      kept = Message.where(source_id: 'GONE').sole
      expect([kept.id, kept.content, kept.attachments.count]).to eq([deleted.id, 'Mensagem apagada', 0])
    end

    it 'keeps the revoke another copy received' do
      sent = message_in(first_thread, source_id: 'REVOKED', message_type: :outgoing, sender: nil, content: 'oi')
      message_in(second_thread, source_id: 'REVOKED', sender: participant, content: 'oi', content_attributes: { deleted_by_contact: true })

      merge

      expect(Message.find(sent.id).content_attributes['deleted_by_contact']).to be(true)
    end

    it 'keeps the latest edit when copies stored different ones' do
      older = message_in(first_thread, source_id: 'TWICE', sender: participant, content: 'primeira edição',
                                       content_attributes: { is_edited: true, previous_content: 'original', edited_at: 1_000 })
      message_in(second_thread, source_id: 'TWICE', sender: participant, content: 'segunda edição',
                                content_attributes: { is_edited: true, previous_content: 'original', edited_at: 2_000 })

      merge

      kept = Message.where(source_id: 'TWICE').sole
      expect([kept.id, kept.content, kept.content_attributes['edited_at'], kept.content_attributes['previous_content']])
        .to eq([older.id, 'segunda edição', 2_000, 'original'])
    end

    it 'shows the file it adopted rather than the download that failed' do
      sent = message_in(first_thread, source_id: 'FAILED', message_type: :outgoing, sender: nil, content: nil,
                                      content_attributes: { is_unsupported: true })
      create(:message, :with_attachment, account: account, inbox: second_inbox, conversation: second_thread, source_id: 'FAILED',
                                         sender: participant, content: nil)

      merge

      expect(Message.find(sent.id).content_attributes['is_unsupported']).to be_blank
    end

    it 'takes the dropped copies out of the advanced search index' do
      allow(ChatwootApp).to receive(:advanced_search_allowed?).and_return(true)
      message_in(first_thread, source_id: 'IDX', message_type: :outgoing, sender: nil)
      dropped = message_in(second_thread, source_id: 'IDX', sender: participant)

      merge

      expect(Searchkick::ProcessBatchJob).to have_been_enqueued.with(class_name: 'Message', record_ids: [dropped.id.to_s])
    end

    it 'points what referred to a dropped copy at the one kept' do
      kept = message_in(first_thread, source_id: 'REF', message_type: :outgoing, sender: nil)
      dropped = message_in(second_thread, source_id: 'REF', sender: participant)
      reaction = message_in(second_thread, source_id: 'REACT', sender: participant, content: '👍',
                                           content_attributes: { is_reaction: true, in_reply_to: dropped.id })
      scheduled = create(:scheduled_message, account: account, inbox: second_inbox, conversation: second_thread, author: agent)
      scheduled.update_columns(status: ScheduledMessage.statuses[:sent], message_id: dropped.id) # rubocop:disable Rails/SkipsModelValidations
      notice = create(:notification, account: account, user: agent, primary_actor: dropped, notification_type: 'conversation_mention')

      merge

      expect(Message.exists?(dropped.id)).to be(false)
      expect(reaction.reload.content_attributes['in_reply_to']).to eq(kept.id)
      expect(scheduled.reload.message_id).to eq(kept.id)
      expect(notice.reload.primary_actor_id).to eq(kept.id)
    end
  end

  # Review round 3 of #1086.
  describe 'what the verdict of the review found' do
    def sql_during(&)
      statements = []
      callback = ->(*, payload) { statements << payload[:sql] }
      ActiveSupport::Notifications.subscribed(callback, 'sql.active_record', &)
      statements
    end

    # Bug: a caption the latest edit removed came back from an older copy.
    it 'keeps a caption the latest edit removed' do
      edited = message_in(first_thread, source_id: 'CAP', sender: participant, content: '',
                                        content_attributes: { 'is_edited' => true, 'edited_at' => 2.hours.ago.to_i })
      message_in(second_thread, source_id: 'CAP', sender: participant, content: 'legenda antiga')

      merge

      expect(Message.where(source_id: 'CAP').sole).to have_attributes(id: edited.id, content: '')
    end

    # Bug: the placeholder one session stored was kept over the card another one decoded.
    it 'keeps the decoded copy over a placeholder' do
      message_in(first_thread, source_id: 'RICH', sender: participant, content: nil, content_attributes: { 'is_unsupported' => true })
      card = message_in(second_thread, source_id: 'RICH', sender: participant, content: 'cartão',
                                       content_attributes: { 'rich' => { 'title' => 'Oferta' } })

      merge

      expect(Message.where(source_id: 'RICH').sole).to have_attributes(id: card.id, content: 'cartão')
    end

    # Bug: a greeting or an automatic message is stored as a template and left without its number.
    it 'names the number a template message was sent through' do
      greeting = message_in(first_thread, message_type: :template, sender: nil, content: 'Olá')

      merge

      expect(greeting.reload.sent_via_inbox_id).to eq(first_inbox.id)
    end

    # Bug: the owner model already named the inbox that relayed a message into the owner's
    # conversation, and the merge put the owner's inbox in its place.
    it 'keeps the inbox an owner-model relay already named' do
      relayed = message_in(first_thread, source_id: 'RELAY', sender: participant,
                                         content_attributes: { Whatsapp::Groups::Admission::DELIVERED_BY => second_inbox.id })

      merge

      expect(relayed.reload.content_attributes[Whatsapp::Groups::Admission::DELIVERED_BY]).to eq(second_inbox.id)
    end

    # Bug: what another number of the account wrote became outgoing before the delivering inbox was
    # named, so a file of it was fetched through a session that never issued its reference.
    it 'names the inbox that delivered what another number of the account wrote' do
      second_inbox.channel.update_columns(phone_number: '+5511977776666') # rubocop:disable Rails/SkipsModelValidations
      echoed = message_in(first_thread, source_id: 'ECHO', sender: create(:contact, account: account, phone_number: '+5511977776666'))

      merge

      expect(echoed.reload).to be_outgoing
      expect(echoed.content_attributes[Whatsapp::Groups::Admission::DELIVERED_BY]).to eq(first_inbox.id)
    end

    # Bug: the merge did not take the database lock a conversation started by an agent takes, so
    # both could open the group's conversation at once.
    it 'locks the group row of the system inbox before it picks the conversation' do
      row = system_row
      statements = sql_during { merge }

      expect(statements).to include(a_string_matching(/FROM "contact_inboxes" WHERE "contact_inboxes"."id" = \$1 LIMIT \$2 FOR UPDATE/))
      expect(row.reload).to be_present
    end

    # Bug: the attributes were read without a row lock and written back whole, over a delete an
    # agent made in between.
    it 'locks the messages whose attributes it rewrites' do
      message_in(first_thread, source_id: 'LOCK', sender: participant)

      expect(sql_during { merge }).to include(a_string_matching(/FROM "messages" .* FOR UPDATE/))
    end

    # Bug: a group whose old conversations are all of inboxes it is off in got one of them as its
    # conversation, notes included, which any inbox turned on later would show.
    it 'opens a conversation of its own when the group is on in none of the inboxes' do
      first_row.update_columns(group_enabled: false) # rubocop:disable Rails/SkipsModelValidations
      note = message_in(first_thread, message_type: :outgoing, private: true, sender: agent, content: 'só da caixa')
      received = message_in(first_thread, source_id: 'OFF', sender: participant)

      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original
      merge

      expect(group_thread).not_to eq(first_thread)
      expect(group_thread.messages).to include(received)
      expect(note.reload.conversation_id).to eq(first_thread.id)
      expect(Rails.configuration.dispatcher).not_to have_received(:dispatch).with(Conversation::CONVERSATION_CREATED, any_args)
    end

    # Bug: an inbox whose provider takes no part in groups counted as one the group is on in.
    it 'counts an inbox whose provider takes no part in groups as off' do
      cloud = create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false).inbox
      cloud_row = create(:contact_inbox, contact: group_contact, inbox: cloud, source_id: '120363000000000009', group_enabled: true)
      cloud_thread = thread_in(cloud_row, last_activity_at: 1.hour.ago)
      note = message_in(cloud_thread, message_type: :outgoing, private: true, sender: agent, content: 'da nuvem')
      message_in(cloud_thread, source_id: 'CLOUD', sender: participant)

      merge

      expect(note.reload.conversation).not_to eq(group_thread)
    end

    # Bug: the same group message recorded by two inboxes started two Captain episodes at the same
    # moment, and moving both into one conversation broke its unique boundary on every run.
    it 'keeps two Captain episodes that started at the same moment', if: defined?(ConversationOutcome) do
      assistant = create(:captain_assistant, account: account)
      at = 3.days.ago
      [first_thread, second_thread].each do |conversation|
        ConversationOutcome.create!(account: account, assistant: assistant, conversation: conversation, inbox: conversation.inbox,
                                    started_at: at, episode_trigger: 'initial')
      end

      merge

      expect(ConversationOutcome.where(conversation_id: group_thread.id).count).to eq(2)
    end

    # Bug: the same SLA applied to two old conversations kept one, and the events of the other were
    # left pointing at the one dropped.
    it 'keeps the events of an SLA applied to two old conversations', if: defined?(AppliedSla) do
      policy = create(:sla_policy, account: account)
      create(:applied_sla, account: account, sla_policy: policy, conversation: first_thread)
      dropped = create(:applied_sla, account: account, sla_policy: policy, conversation: second_thread)
      event = create(:sla_event, applied_sla: dropped, conversation: second_thread)

      merge

      expect(event.reload.applied_sla).to be_present
      expect(event.applied_sla.conversation_id).to eq(group_thread.id)
    end
  end

  describe 'what the merge lost for good' do
    def card_in(conversation, name, phone, **attrs)
      message_in(conversation, source_id: 'SHARE', sender: participant, content: [name, phone].compact.join(' - '), **attrs).tap do |card|
        card.attachments.create!(account: account, file_type: :contact, fallback_title: phone, meta: { firstName: name }.compact)
      end
    end

    def cards = Message.where(source_id: 'SHARE').order(:id).map { |card| card.attachments.sole.fallback_title }

    # Bug: every card of one share has the share's WhatsApp id, so all but one were taken for copies.
    it 'keeps every card of a share, one copy of each' do
      card_in(first_thread, 'Ana', '+5511911110000')
      card_in(first_thread, 'Bia', '+5511922220000')
      card_in(second_thread, 'Ana', '+5511911110000')
      card_in(second_thread, 'Bia', '+5511922220000')

      merge

      expect(cards).to contain_exactly('+5511911110000', '+5511922220000')
    end

    # Bug: a share revoked before the upgrade kept its deletion on one card only, and the other cards
    # came back readable from another inbox.
    it 'keeps a share deleted in one inbox deleted as a whole' do
      2.times do
        message_in(first_thread, source_id: 'SHARE', sender: participant, content: 'Mensagem apagada', content_attributes: { deleted: true })
      end
      card_in(second_thread, 'Ana', '+5511911110000')
      card_in(second_thread, 'Bia', '+5511922220000')

      merge

      expect(Message.where(source_id: 'SHARE').map(&:deleted?)).to eq([true])
    end

    it 'takes a card one provider stored without a name for the same card' do
      card_in(first_thread, 'Ana', '+5511911110000')
      message_in(second_thread, source_id: 'SHARE', sender: participant, content: '+5511911110000').tap do |card|
        card.attachments.create!(account: account, file_type: :contact, fallback_title: '+5511911110000', meta: {})
      end

      merge

      expect(cards).to eq(['+5511911110000'])
    end

    # Bug: two people sharing one number were taken for one card.
    it 'keeps two cards with one phone and different names' do
      card_in(first_thread, 'Ana', '+5511933330000')
      card_in(first_thread, 'Bia', '+5511933330000')
      card_in(second_thread, 'Ana', '+5511933330000')

      merge

      expect(Message.where(source_id: 'SHARE').map { |card| card.attachments.sole.meta['firstName'] }).to contain_exactly('Ana', 'Bia')
    end

    # Bug: two cards of one delivery with one phone, one of them unnamed, were taken for copies.
    it 'keeps every card of one delivery, a nameless one beside a named one with its phone' do
      card_in(first_thread, 'Ana', '+5511933330000')
      card_in(first_thread, nil, '+5511933330000')

      merge

      expect(Message.where(source_id: 'SHARE').count).to eq(2)
    end

    # Bug: the nameless copy was the oldest, so it was kept and the name went with the dropped one.
    it 'keeps the name another copy of a card holds' do
      kept = card_in(second_thread, nil, '+5511911110000')
      card_in(first_thread, 'Ana', '+5511911110000')

      merge

      survivor = Message.where(source_id: 'SHARE').sole
      expect([survivor.id, survivor.content, survivor.attachments.sole.meta['firstName']]).to eq([kept.id, 'Ana - +5511911110000', 'Ana'])
    end

    it 'keeps the cards of a share only one inbox stored' do
      card_in(first_thread, 'Ana', '+5511911110000')
      card_in(first_thread, 'Bia', '+5511922220000')

      merge

      expect(cards).to contain_exactly('+5511911110000', '+5511922220000')
    end

    it 'takes a copy of the share a session could not read for a copy of a card, not for a message of its own' do
      card_in(first_thread, 'Ana', '+5511911110000')
      card_in(first_thread, 'Bia', '+5511922220000')
      message_in(second_thread, source_id: 'SHARE', sender: participant, content: nil, content_attributes: { 'is_unsupported' => true })

      merge

      expect(cards).to contain_exactly('+5511911110000', '+5511922220000')
    end

    # Bug: the copy the account sent was kept over the one still waiting for its history file, and
    # the reference that could fetch it was dropped with the other copy.
    it 'keeps the history file reference a dropped copy was waiting on, fetched through the inbox that got it' do
      sent = message_in(first_thread, source_id: 'LATE', message_type: :outgoing, sender: nil, content: nil,
                                      content_attributes: { is_unsupported: true })
      message_in(second_thread, source_id: 'LATE', sender: participant, content: nil,
                                content_attributes: { 'is_unsupported' => true, 'history_media' => true, 'pending_media' => { 'id' => 'REF' } })

      merge

      kept = Message.where(source_id: 'LATE').sole
      expect(kept.id).to eq(sent.id)
      expect(kept.content_attributes.slice('history_media', 'pending_media', 'is_unsupported'))
        .to eq('history_media' => true, 'pending_media' => { 'id' => 'REF' }, 'is_unsupported' => true)
      expect(Message.history_media_of(second_inbox).history_media_pending).to include(kept)
      expect(Message.history_media_of(first_inbox).history_media_pending).not_to include(kept)
    end

    it 'does not ask for a file the kept copy already took from another copy' do
      sent = message_in(first_thread, source_id: 'HAS', message_type: :outgoing, sender: nil, content: nil,
                                      content_attributes: { is_unsupported: true })
      create(:message, :with_attachment, account: account, inbox: second_inbox, conversation: second_thread, source_id: 'HAS', sender: participant)
      message_in(second_thread, source_id: 'HAS', sender: participant, content: nil,
                                content_attributes: { 'history_media' => true, 'pending_media' => { 'id' => 'REF' } })

      merge

      expect(Message.find(sent.id).content_attributes.slice('history_media', 'pending_media')).to be_empty
    end

    # Bug: a reference whose download gave up keeps its descriptor without the flag, and was taken
    # for one still waiting, on the kept copy and from a dropped one.
    it 'takes the reference still waiting, not one whose download gave up, as a placeholder' do
      sent = message_in(first_thread, source_id: 'STALE', message_type: :outgoing, sender: nil, content: nil,
                                      content_attributes: { 'pending_media' => { 'id' => 'OLD' } })
      message_in(second_thread, source_id: 'STALE', sender: participant, content: nil,
                                content_attributes: { 'is_unsupported' => true, 'pending_media' => { 'id' => 'GAVE_UP' } })
      message_in(second_thread, source_id: 'STALE', sender: participant, content: nil,
                                content_attributes: { 'is_unsupported' => true, 'history_media' => true, 'pending_media' => { 'id' => 'REF' } })

      merge

      expect(Message.find(sent.id).content_attributes.slice('history_media', 'pending_media', 'is_unsupported'))
        .to eq('history_media' => true, 'pending_media' => { 'id' => 'REF' }, 'is_unsupported' => true)
    end

    # Bug: who wrote an old message was read off the contact's phone today, so a contact edited or
    # merged into a number of the account turned what a participant wrote into the account's.
    it 'reads who wrote a message off the author it recorded, not the contact as it is now' do
      second_inbox.channel.update_columns(phone_number: '+5511977776666') # rubocop:disable Rails/SkipsModelValidations
      edited_later = create(:contact, account: account, phone_number: '+5511977776666')
      theirs = message_in(first_thread, source_id: 'THEIRS', sender: edited_later,
                                        content_attributes: { 'external_author' => { 'phone' => '5511955554444' } })
      ours = message_in(first_thread, source_id: 'OURS', sender: participant,
                                      content_attributes: { 'external_author' => { 'phone' => '5511977776666' } })

      merge

      expect(theirs.reload).to have_attributes(message_type: 'incoming', sender: edited_later, sent_via_inbox_id: nil)
      expect(ours.reload).to have_attributes(message_type: 'outgoing', sender: nil, sent_via_inbox_id: second_inbox.id)
    end

    # Bug: a copy stored by a provider that records no author fell back to the contact as it is now,
    # became the account's, and won over the copy that recorded the participant.
    it 'reads the author another copy of the message recorded' do
      second_inbox.channel.update_columns(phone_number: '+5511977776666') # rubocop:disable Rails/SkipsModelValidations
      edited_later = create(:contact, account: account, phone_number: '+5511977776666')
      message_in(first_thread, source_id: 'BOTH', sender: edited_later, content_attributes: { 'external_author' => { 'phone' => '5511955554444' } })
      message_in(second_thread, source_id: 'BOTH', sender: edited_later)

      merge

      expect(Message.where(source_id: 'BOTH').sole).to have_attributes(message_type: 'incoming', sender: edited_later)
    end

    it 'reads a recorded LID the same way' do
      second_inbox.channel.update_columns(provider_connection: { 'lid' => '99887766' }) # rubocop:disable Rails/SkipsModelValidations
      merged_later = create(:contact, account: account, identifier: '99887766@lid')
      theirs = message_in(first_thread, source_id: 'LID', sender: merged_later, content_attributes: { 'external_author' => { 'lid' => '11223344' } })
      ours = message_in(first_thread, source_id: 'OWN', sender: participant, content_attributes: { 'external_author' => { 'lid' => '99887766@lid' } })

      merge

      expect(theirs.reload).to have_attributes(message_type: 'incoming', sender: merged_later, sent_via_inbox_id: nil)
      expect(ours.reload).to have_attributes(message_type: 'outgoing', sent_via_inbox_id: second_inbox.id)
    end
  end

  describe 'what hangs off an old conversation' do
    it 'moves it to the group conversation before the old one is deleted' do
      surveyed = message_in(second_thread, source_id: 'CSAT', message_type: :outgoing, sender: nil)
      answer = create(:csat_survey_response, account: account, conversation: second_thread, message: surveyed, contact: participant)
      notice = create(:notification, account: account, user: agent, primary_actor: second_thread)
      recurring = create(:recurring_scheduled_message, conversation: first_thread)

      merge

      expect([answer.reload.conversation_id, notice.reload.primary_actor_id, recurring.reload.conversation_id]).to all(eq(group_thread.id))
      expect([recurring.sent_via_inbox_id, recurring.inbox_id]).to eq([first_inbox.id, group_thread.inbox_id])
    end

    it 'leaves out who cannot see the group conversation and what would run on a conversation that goes' do
      outsider = create(:user, account: account, role: :agent)
      create(:inbox_member, user: outsider, inbox: second_inbox)
      create(:conversation_participant, conversation: second_thread, user: outsider)
      create(:conversation_participant, conversation: first_thread, user: agent)
      # Written by the system inbox release, whose participants were checked against the group's audience.
      build(:conversation_participant, conversation: system_thread, user: agent).save!(validate: false)
      pending_run = create(:automation_rule_pending_execution, account: account, conversation: first_thread)

      merge

      expect(ConversationParticipant.where(conversation_id: group_thread.id).pluck(:user_id)).to eq([agent.id])
      expect(AutomationRulePendingExecution.exists?(pending_run.id)).to be(false)
    end

    it 'keeps every Captain episode of the old conversations, as episodes of the group conversation', if: defined?(ConversationOutcome) do
      target = system_thread
      assistant = create(:captain_assistant, account: account)
      outcome = lambda do |conversation, started_at|
        ConversationOutcome.create!(account: account, assistant: assistant, conversation: conversation, inbox: conversation.inbox,
                                    started_at: started_at, episode_trigger: 'initial')
      end
      old_episode = outcome.call(first_thread, 3.days.ago)
      own_episode = outcome.call(target, 1.day.ago)

      merge

      expect(ConversationOutcome.where(conversation_id: target.id).order(:started_at).map { |o| [o.id, o.episode_trigger, o.ended_at&.to_i] })
        .to eq([[old_episode.id, 'initial', own_episode.started_at.to_i], [own_episode.id, 'reopen', nil]])
    end

    it 'keeps the private notes of an inbox the group is off in out of the group conversation' do
      # The newest is the inbox the group is off in.
      shared = message_in(first_thread, message_type: :outgoing, private: true, sender: agent, content: 'da caixa ligada')
      note = message_in(second_thread, message_type: :outgoing, private: true, sender: create(:user, account: account), content: 'só nossa')
      message_in(second_thread, source_id: 'PUBLIC', sender: participant)

      merge

      expect(merge).to be_nil
      expect(group_thread.id).to eq(first_thread.id)
      expect(note.reload.conversation_id).to eq(second_thread.id)
      expect(Message.find_by(source_id: 'PUBLIC').conversation_id).to eq(group_thread.id)
      expect(shared.reload.conversation_id).to eq(group_thread.id)
    end

    it 'takes the bot off the conversation it promotes, which the system inbox does not run' do
      Whatsapp::Groups::Enable.new(contact_inbox: second_row).perform
      bot = create(:agent_bot, account: account)
      second_thread.update_columns(assignee_agent_bot_id: bot.id, ai_assignee_type: 'AgentBot', status: Conversation.statuses[:pending]) # rubocop:disable Rails/SkipsModelValidations
      first_thread.update!(status: :resolved)

      merge

      expect(group_thread).to have_attributes(id: second_thread.id, assignee_agent_bot_id: nil, ai_assignee_type: nil, status: 'open')
    end

    context 'with the Kanban of the Pro edition' do
      let(:connection) { ActiveRecord::Base.connection }

      around { |example| connection.unprepared_statement { example.run } }

      before { connection.add_column(:conversations, :kanban_task_id, :bigint) }

      def task_of(conversation) = connection.select_value("SELECT kanban_task_id FROM conversations WHERE id = #{conversation.id}")

      it 'keeps the task an old conversation was linked to on the group conversation' do
        Whatsapp::Groups::Enable.new(contact_inbox: second_row).perform
        connection.exec_update("UPDATE conversations SET kanban_task_id = 77 WHERE id = #{first_thread.id}")

        merge

        expect(task_of(group_thread)).to eq(77)
      end

      it 'keeps the task the group conversation has when an old one was linked to another' do
        target = system_thread
        connection.exec_update("UPDATE conversations SET kanban_task_id = 88 WHERE id = #{target.id}")
        connection.exec_update("UPDATE conversations SET kanban_task_id = 77 WHERE id = #{first_thread.id}")

        merge

        expect(task_of(target)).to eq(88)
      end
    end

    it 'stops the whole merge when an old conversation would be deleted with something still on it' do
      system_thread
      message_in(first_thread, source_id: 'KEEP', sender: participant, created_at: 3.days.ago)
      first_thread.update!(label_list: %w[antigo])
      create(:reporting_event, account: account, inbox: first_inbox, conversation: first_thread)
      allow(Whatsapp::Groups::HistoryMerge::Repoint).to receive(:remap).and_wrap_original do |original, table, *args, **kwargs|
        original.call(table, *args, **kwargs) unless table == 'reporting_events'
      end

      expect { merge }.to raise_error(Whatsapp::Groups::HistoryMerge::Dependents::NotEmpty, /reporting_events=1/)
      expect(Message.find_by(source_id: 'KEEP').conversation_id).to eq(first_thread.id)
      expect(first_thread.reload.label_list).to eq(%w[antigo])
    end
  end

  describe 'the handling' do
    let(:system_conversation) { system_thread(status: :resolved) }

    before { system_conversation }

    it 'carries the labels, assignee and status a failed run left in the old conversations, when it runs again' do
      first_thread.update!(assignee: agent, label_list: %w[antigo])
      second_thread.update!(status: :resolved)
      allow(Whatsapp::Groups::HistoryMerge::Dependents).to receive(:new).and_raise(ActiveRecord::StatementInvalid, 'boom')
      expect { merge }.to raise_error(ActiveRecord::StatementInvalid)
      allow(Whatsapp::Groups::HistoryMerge::Dependents).to receive(:new).and_call_original

      merge

      expect(system_conversation.reload).to have_attributes(assignee: agent, status: 'open', label_list: %w[antigo])
    end

    it 'does not hand the group conversation to an agent who cannot see it' do
      outsider = create(:user, account: account, role: :agent)
      create(:inbox_member, user: outsider, inbox: second_inbox)
      second_thread.update!(assignee: outsider)

      merge

      expect(system_conversation.reload.assignee).to be_nil
    end

    it 'does not put a person beside the AI the group conversation is assigned to' do
      bot = create(:agent_bot, account: account)
      system_conversation.update_columns(assignee_agent_bot_id: bot.id, ai_assignee_type: 'AgentBot') # rubocop:disable Rails/SkipsModelValidations
      first_thread.update!(assignee: agent)
      second_thread.update!(status: :resolved)

      merge

      expect(system_conversation.reload).to have_attributes(assignee_id: nil, assignee_agent_bot_id: bot.id)
    end

    it 'keeps the assignee the group conversation has' do
      own = create(:user, account: account, role: :agent)
      create(:inbox_member, user: own, inbox: first_inbox)
      system_conversation.update_columns(assignee_id: own.id) # rubocop:disable Rails/SkipsModelValidations
      second_thread.update!(assignee: agent)

      merge

      expect(system_conversation.reload.assignee).to eq(own)
    end

    it 'takes the assignee from the most recently active open conversation' do
      other = create(:user, account: account, role: :agent)
      create(:inbox_member, user: other, inbox: first_inbox)
      # rubocop:disable Rails/SkipsModelValidations
      first_thread.update_columns(assignee_id: other.id)
      second_thread.update_columns(assignee_id: agent.id)
      # rubocop:enable Rails/SkipsModelValidations

      merge

      expect(system_conversation.reload.assignee).to eq(agent)
    end

    it 'does not hand the group conversation to an agent outside the team it has' do
      team = create(:team, account: account)
      system_conversation.update_columns(team_id: team.id) # rubocop:disable Rails/SkipsModelValidations
      first_thread.update!(assignee: agent)
      second_thread.update!(status: :resolved)

      merge

      expect(system_conversation.reload).to have_attributes(assignee_id: nil, team_id: team.id)
    end

    it 'keeps the time the group conversation was seen, and takes the latest activity of any of them' do
      # rubocop:disable Rails/SkipsModelValidations
      system_conversation.update_columns(agent_last_seen_at: 3.days.ago, last_activity_at: 3.days.ago)
      second_thread.update_columns(agent_last_seen_at: 1.hour.ago, last_activity_at: 2.hours.ago)
      # rubocop:enable Rails/SkipsModelValidations

      merge

      system_conversation.reload
      expect(system_conversation.agent_last_seen_at).to be_within(1.second).of(3.days.ago)
      expect(system_conversation.last_activity_at).to be_within(1.second).of(2.hours.ago)
    end

    it 'counts as an answer only what counts as one when it is written' do
      waiting = message_in(first_thread, source_id: 'Q', sender: participant, created_at: 3.days.ago)
      message_in(first_thread, source_id: 'AUTO', message_type: :outgoing, sender: nil, created_at: 2.days.ago,
                               content_attributes: { automation_rule_id: 5 })

      merge

      expect(system_conversation.reload.waiting_since).to be_within(1.second).of(waiting.created_at)
    end

    it 'counts a message written in the same second after the answer as waiting' do
      at = 2.days.ago.change(usec: 0)
      message_in(first_thread, source_id: 'A', message_type: :outgoing, sender: agent, created_at: at)
      message_in(first_thread, source_id: 'B', sender: participant, created_at: at)

      merge

      expect(system_conversation.reload.waiting_since).to eq(at)
    end

    it 'keeps each clock by its own rule' do
      message_in(first_thread, source_id: 'ANSWERED', sender: participant, created_at: 4.days.ago)
      message_in(first_thread, source_id: 'R', message_type: :outgoing, sender: agent, created_at: 3.days.ago)
      waiting = message_in(second_thread, source_id: 'W', sender: participant, created_at: 2.days.ago)
      # rubocop:disable Rails/SkipsModelValidations
      first_thread.update_columns(first_reply_created_at: 5.days.ago, last_message_at: 2.days.ago, agent_last_seen_at: 2.days.ago)
      system_conversation.update_columns(first_reply_created_at: 1.day.ago, last_activity_at: 1.hour.ago, last_message_at: 1.hour.ago,
                                         agent_last_seen_at: nil)
      second_thread.update_columns(status: Conversation.statuses[:open], agent_last_seen_at: nil)
      # rubocop:enable Rails/SkipsModelValidations

      merge

      system_conversation.reload
      expect(system_conversation.first_reply_created_at).to be_within(1.second).of(5.days.ago)
      expect(system_conversation.last_activity_at).to be_within(1.second).of(1.hour.ago)
      expect(system_conversation.last_message_at).to be_within(1.second).of(1.hour.ago)
      expect(system_conversation.agent_last_seen_at).to be_within(1.second).of(2.days.ago)
      expect(system_conversation.waiting_since).to be_within(1.second).of(waiting.created_at)
    end
  end
end
