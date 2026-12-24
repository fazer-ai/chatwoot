require 'rails_helper'

# A reply sent from the dashboard in one replica of a WhatsApp group (#1186): it has no WhatsApp id when
# it is created, so it joins the group's shared content when the provider confirms the id, before or
# after the echo the account's other numbers receive. Four replicas, X being the one that answers.
RSpec.describe MessageGroupContent do
  let(:model) { Whatsapp::Session::Model }
  let(:account) { create(:account) }
  let(:agent) { create(:user, account: account, role: :administrator) }
  let(:channels) do
    (1..4).map do |n|
      create(:channel_whatsapp, account: account, phone_number: "+554190000000#{n}", provider: 'native', validate_provider_config: false,
                                sync_templates: false)
    end
  end
  let(:channel_x) { channels[0] }
  let(:channel_y) { channels[1] }
  let(:group) { model::Address.group('120363041234567891') }
  let(:participant) { model::Party.new(phone: '5541999990000', lid: '182736451928374', push_name: 'Ana Souza') }
  let(:number_x) { model::Party.new(phone: channel_x.phone_number.delete('+'), lid: nil, push_name: 'X') }
  let(:id) { '3EB0REPLY' }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    allow(Whatsapp::Session::Registry).to receive(:capabilities_for).and_return(%w[groups])
    allow(Contacts::SyncGroupJob).to receive(:perform_later)
    allow(Whatsapp::Groups::DescribeJob).to receive(:perform_later)
    channels.each do |channel|
      receive_message(channel, '3EB0SEEN')
      Whatsapp::Groups::Enable.new(contact_inbox: channel.inbox.contact_inboxes.find_by!(source_id: group.id)).perform
      receive_message(channel, '3EB0FIRST')
    end
  end

  after { Current.reset }

  def dispatch(channel, payload)
    Whatsapp::Session::Inbound::Dispatcher.dispatch(channel, model::Event.build(payload, epoch: 1, seq: 1))
  end

  def receive_message(channel, id, text: 'oi grupo', sender: participant)
    message = model::InboundMessage.new(id: id, chat: group, sender: sender, from_me: channel.phone_number.delete('+') == sender.phone,
                                        timestamp: (1.minute.from_now.to_f * 1000).to_i, content: model::Content::Text.new(body: text))
    dispatch(channel, model::Events::MessageReceived.new(message: message))
  end

  def echo(channel, text: 'Resposta') = receive_message(channel, id, text: text, sender: number_x)

  # The echo of a message this inbox's phone could not decrypt in time.
  def unreadable_echo(channel)
    message = model::InboundMessage.new(id: id, chat: group, sender: number_x, from_me: false, timestamp: (1.minute.from_now.to_f * 1000).to_i,
                                        content: model::Content::Unsupported.new(reason: 'undecryptable'))
    dispatch(channel, model::Events::MessageReceived.new(message: message))
  end

  def edit(channel, text, message_id = id, at: 1_000_000)
    dispatch(channel, model::Events::MessageEdited.new(chat: group, message_id: message_id, content: model::Content::Text.new(body: text),
                                                       timestamp: at))
  end

  def revoke(channel, message_id = id, by: 'contact')
    dispatch(channel, model::Events::MessageRevoked.new(chat: group, sender: nil, message_id: message_id, message_author: nil, by: by,
                                                        timestamp: 2_000_000))
  end

  def replica(channel) = channel.inbox.conversations.sole

  def reply(text = 'Resposta', **attributes)
    create(:message, account: account, inbox: channel_x.inbox, conversation: replica(channel_x), message_type: :outgoing, sender: agent,
                     content: text, **attributes)
  end

  # What the send does with the id the provider answered with.
  def confirm(message, source_id = id)
    Whatsapp::Session::Outbound::SourceIdReservation.assign(Message.find(message.id), { source_id: source_id })
  end

  def attach(message, bytes)
    Attachment.create!(message: message, account_id: account.id, file_type: :image,
                       file: { io: StringIO.new(bytes), filename: 'foto.png', content_type: 'image/png' })
  end

  def row(channel) = channel.inbox.messages.find_by!(source_id: id)
  def shared = GroupMessageContent.find_by!(source_id: id)

  # MESSAGE_UPDATED announcements per row while the block runs.
  def announcements
    seen = Hash.new(0)
    allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original
    allow(Rails.configuration.dispatcher).to receive(:dispatch)
      .with(Events::Types::MESSAGE_UPDATED, anything, hash_including(:message)) { |*_, payload| seen[payload[:message].id] += 1 }
    yield
    seen
  end

  describe 'the confirmation of the send' do
    it 'joins the reply to the shared content that the echo then reads' do
      sent = reply('Olá **time**')
      confirm(sent)
      echo(channel_y, text: 'Olá *time*')

      expect(row(channel_y).group_message_content_id).to eq(sent.reload.group_message_content_id).and be_present
      expect([sent.content, row(channel_y).content]).to all(eq('Olá **time**'))
      expect(sent.read_attribute(:content)).to be_nil
    end

    it "joins the echo that came first, with the sender's text, and tells its replica" do
      sent = reply('Olá **time**')
      echo(channel_y, text: 'Olá *time*')

      seen = announcements { confirm(sent) }

      expect(row(channel_y).group_message_content_id).to eq(sent.reload.group_message_content_id).and be_present
      expect([sent.content, row(channel_y).content]).to all(eq('Olá **time**'))
      expect(seen[row(channel_y).id]).to eq(1)
    end

    it 'keeps an edit and a revoke the echo took before the confirmation' do
      sent = reply('Entrega na terça')
      echo(channel_y, text: 'Entrega na terça')
      edit(channel_y, 'Entrega na quarta')
      revoke(channel_y)

      confirm(sent)

      expect(sent.reload).to have_attributes(content: 'Entrega na quarta', is_edited: true, previous_content: 'Entrega na terça',
                                             edited_at: 1_000_000, deleted_by_contact: true)
    end

    it 'keeps an edit made in the dashboard before the confirmation, and does not announce it again' do
      sent = reply('Entrega na terça')
      sent.update!(content: 'Entrega na quarta', is_edited: true, previous_content: 'Entrega na terça')
      echo(channel_y, text: 'Entrega na terça')
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original

      confirm(sent)

      expect(Rails.configuration.dispatcher).not_to have_received(:dispatch).with(Events::Types::MESSAGE_EDITED, any_args)
      expect(row(channel_y)).to have_attributes(content: 'Entrega na quarta', is_edited: true, previous_content: 'Entrega na terça')
    end

    it 'keeps a deletion, whichever side made it before the confirmation' do
      sent = reply('Olá')
      echo(channel_y, text: 'Olá')
      revoke(channel_y, by: 'self')
      confirm(sent)
      expect(sent.reload).to have_attributes(deleted: true, content: row(channel_y).content)
      expect(sent.content).not_to eq('Olá')

      other = reply('Olá')
      receive_message(channel_y, 'OTHER', text: 'Olá', sender: number_x)
      edit(channel_y, 'Oi', 'OTHER')
      other.update!(content: 'apagada', content_attributes: { deleted: true })
      confirm(other, 'OTHER')
      expect(channel_y.inbox.messages.find_by!(source_id: 'OTHER')).to have_attributes(content: 'apagada', deleted: true, is_edited: nil)
    end

    it 'takes a reply deleted while it was being sent off every replica' do
      sent = reply
      attach(sent, 'um')
      echo(channel_y)
      attach(row(channel_y), 'um')
      sent.update!(content: I18n.t('conversations.messages.deleted'), content_attributes: { deleted: true })

      expect(confirm(sent)).to eq(:revoke)

      expect(row(channel_y)).to be_deleted
      expect(row(channel_y).content).to eq(I18n.t('conversations.messages.deleted'))
      expect(Attachment.count).to eq(0)
    end

    it "joins an inbox's automatic message too" do
      sent = reply('Estamos fechados', message_type: :template)
      echo(channel_y, text: 'Estamos fechados')

      confirm(sent)

      expect(row(channel_y).group_message_content_id).to eq(sent.reload.group_message_content_id).and be_present
    end

    it "joins an echo that could not be read at first, once it can, keeping the sender's text" do
      sent = reply('Olá **time**')
      unreadable_echo(channel_y)
      confirm(sent)
      expect(row(channel_y).group_message_content_id).to be_nil

      echo(channel_y, text: 'Olá *time*')

      expect(row(channel_y).group_message_content_id).to eq(sent.reload.group_message_content_id).and be_present
      expect(row(channel_y)).to have_attributes(content: 'Olá **time**', is_unsupported: nil)
      expect(row(channel_y)).to be_account_echo
      Current.user = agent
      sent.update!(content: 'apagada', content_attributes: { deleted: true })
      expect(row(channel_y)).to have_attributes(content: 'apagada', deleted: true)
    end

    it 'joins an echo that could not be read at first by the edit that made it readable' do
      sent = reply('Entrega na terça')
      unreadable_echo(channel_y)
      confirm(sent)

      seen = announcements { edit(channel_y, 'Entrega na quarta') }

      expect([sent.reload, row(channel_y)]).to all(have_attributes(content: 'Entrega na quarta', is_edited: true,
                                                                   previous_content: 'Entrega na terça', edited_at: 1_000_000))
      expect(row(channel_y).group_message_content_id).to eq(sent.group_message_content_id)
      expect(seen[sent.id]).to eq(1)
    end

    it 'joins such an echo as the message is by then, whatever each side heard meanwhile' do
      sent = reply('Entrega na terça')
      unreadable_echo(channel_y)
      confirm(sent)
      edit(channel_x, 'Entrega na quinta', at: 2_000_000)
      edit(channel_y, 'Entrega na quarta')
      expect(row(channel_y)).to have_attributes(content: 'Entrega na quinta', edited_at: 2_000_000, previous_content: 'Entrega na terça')

      unreadable_echo(channels[2])
      Current.user = agent
      sent.reload.update!(content: 'apagada', content_attributes: { deleted: true })
      Current.reset
      edit(channels[2], 'Entrega na sexta', at: 3_000_000)
      expect(shared.content).to eq('apagada')
      expect(row(channels[2])).to have_attributes(content: 'apagada', deleted: true, is_edited: nil)
    end

    it 'tells the reply of a revoke that such an echo heard before it could be read' do
      sent = reply
      unreadable_echo(channel_y)
      confirm(sent)
      revoke(channel_y)

      echo(channel_y)

      expect(sent.reload.deleted_by_contact).to be(true)
    end

    it 'leaves an unreadable echo out when the message was deleted in its replica' do
      confirm(reply)
      unreadable_echo(channel_y)

      revoke(channel_y, by: 'self')

      expect(row(channel_y).group_message_content_id).to be_nil
      expect(shared.content).to eq('Resposta')
    end

    it 'leaves out a reaction, a contact card, a private note and a row that had its id from the start' do
      card = reply
      card.attachments.create!(account_id: account.id, file_type: :contact, fallback_title: 'Ana')
      created = reply(source_id: 'CLIENT', written_by_client: true)
      confirm(card, 'CARD')
      reaction = reply('👍', content_attributes: { is_reaction: true })
      confirm(reaction, 'REACTION')
      note = reply(private: true)
      confirm(note, 'NOTE')
      created.update!(source_id: 'CLIENT-2')

      expect([card, created, reaction, note].map { |message| message.reload.group_message_content_id }).to all(be_nil)
    end

    it 'moves a reply sent again under another id to the content of that id' do
      sent = reply
      attach(sent, 'um')
      confirm(sent)
      old = shared
      Message.find(sent.id).update!(source_id: nil)

      confirm(sent, '3EB0AGAIN')

      expect(sent.reload.group_message_content).to have_attributes(source_id: '3EB0AGAIN', content: 'Resposta', attachments_message_id: sent.id)
      expect(sent.attachments.count).to eq(1)
      expect(GroupMessageContent).not_to exist(old.id)
    end
  end

  it 'keeps the file with a reply sent again and with the replica that got the first send' do
    sent = reply('foto')
    attach(sent, 'um')
    confirm(sent)
    echo(channel_y, text: 'foto')
    first = row(channel_y)
    Message.find(sent.id).update!(source_id: nil)

    confirm(sent, '3EB0AGAIN')

    expect(sent.reload.attachments.sole.file.download).to eq('um')
    expect(first.reload.attachments.sole.file.download).to eq('um')
    expect(first.content).to eq('foto')
    expect(first.attachments.sole.file.blob).to eq(sent.attachments.sole.file.blob)
  end

  # The move to replicas leaves the file of a reply with no id on the hidden system row, and points both
  # at a record keyed by that row (Whatsapp::Groups::ReplicaMigration::Copier).
  it 'keeps the file of a reply that another row held when its send is confirmed' do
    record = GroupMessageContent.create!(account_id: account.id, group_contact_id: replica(channel_x).contact_id, source_id: 'migrated:1',
                                         content: 'foto')
    held, sent = Array.new(2) { reply(nil).tap { |message| message.update_columns(group_message_content_id: record.id) } } # rubocop:disable Rails/SkipsModelValidations
    attach(Message.find(held.id), 'um')

    confirm(sent)

    expect(sent.reload.group_message_content.source_id).to eq(id)
    expect(sent.attachments.sole.file.download).to eq('um')
    expect(sent.content).to eq('foto')
    expect(held.reload.attachments.sole.file.download).to eq('um')
  end

  it "shows the sender's file in a replica that had given up on its own copy" do
    sent = reply('foto')
    attach(sent, 'um')
    echo(channel_y, text: 'foto')
    row(channel_y).update!(is_unsupported: true)

    confirm(sent)

    expect(row(channel_y).is_unsupported).to be_nil
    expect(row(channel_y).attachments.sole.file.download).to eq('um')
  end

  it 'stays as the echo brought it, or failed to, when the reply has none' do
    [%w[A dois], ['B', nil]].each do |source_id, bytes|
      sent = reply('foto')
      receive_message(channel_y, source_id, text: 'foto', sender: number_x)
      theirs = channel_y.inbox.messages.find_by!(source_id: source_id)
      bytes ? attach(theirs, bytes) : theirs.update!(is_unsupported: true)

      confirm(sent, source_id)

      expect(theirs.reload.is_unsupported).to eq(bytes ? nil : true)
      expect(sent.reload.attachments.map { |file| file.file.download }).to eq([bytes].compact)
    end
  end

  # An HD copy gives a row whose download failed its file (Whatsapp::BaileysHandlers::Concerns::HdCopyHandler).
  it 'is one for every replica when an echo that could not be shown gets its own' do
    sent = reply('foto')
    attach(sent, 'um')
    [channel_y, channels[2]].each { |channel| unreadable_echo(channel) }
    attach(row(channel_y), 'dois')
    row(channel_y).update!(is_unsupported: false)
    expect(shared.attachments_message_id).to eq(row(channel_y).id)

    confirm(sent)
    expect(row(channels[2])).to have_attributes(is_unsupported: true, group_message_content_id: nil)
    attach(row(channels[2]), 'três')
    row(channels[2]).update!(is_unsupported: false)

    expect(Attachment.all.map(&:message_id)).to eq([sent.id])
    expect(row(channels[2]).attachments.sole.file.download).to eq('um')
  end

  describe 'the file' do
    it 'is kept once, held by the reply, when the confirmation comes first' do
      sent = reply('foto')
      file = attach(sent, 'um')
      confirm(sent)
      echo(channel_y, text: 'foto')
      attach(row(channel_y), 'um')

      expect(Attachment.pluck(:id)).to eq([file.id])
      expect(row(channel_y).attachments.map(&:id)).to eq([file.id])
    end

    it "is kept once, the sender's own, when the echo brought a copy first" do
      sent = reply('foto')
      file = attach(sent, 'um')
      echo(channel_y, text: 'foto')
      attach(row(channel_y), 'um')

      seen = announcements { confirm(sent) }

      expect(seen[row(channel_y).id]).to eq(1)
      expect(Attachment.pluck(:id)).to eq([file.id])
      expect(shared.attachments_message_id).to eq(sent.id)
      expect(row(channel_y).attachments.map(&:id)).to eq([file.id])
    end
  end

  describe 'an edit' do
    let!(:sent) { reply('Entrega na terça').tap { |message| confirm(message) } }

    it 'marks every replica as edited, with the text before it, however many inboxes deliver it' do
      channels.drop(1).each { |channel| echo(channel, text: 'Entrega na terça') }

      edit(channel_x, 'Entrega na quarta')
      expect(channels.map { |channel| row(channel).slice(:content, :is_edited, :previous_content, :edited_at).values })
        .to all(eq(['Entrega na quarta', true, 'Entrega na terça', 1_000_000]))

      edit(channel_y, 'Entrega na quarta')
      expect(channels.map { |channel| row(channel).previous_content }).to all(eq('Entrega na terça'))
    end

    # The second inbox applies the edit before the first one's change is copied to its row, so what it
    # reads as the text before the edit is already the edited one.
    it "keeps the text before a participant's edit when the second delivery outruns the copy of the first" do
      channels.first(2).each { |channel| receive_message(channel, 'THEIRS', text: 'um') }
      edit(channel_x, 'dois', 'THEIRS')
      late = channel_y.inbox.messages.find_by!(source_id: 'THEIRS')
      late.update_columns(content_attributes: late.content_attributes.except(*described_class::EDIT_MARKS)) # rubocop:disable Rails/SkipsModelValidations

      edit(channel_y, 'dois', 'THEIRS')

      expect(late.reload).to have_attributes(content: 'dois', is_edited: true, previous_content: 'um')
    end

    it 'reaches a replica that receives the message after it' do
      edit(channel_x, 'Entrega na quarta')
      echo(channel_y, text: 'Entrega na terça')

      expect(row(channel_y)).to have_attributes(content: 'Entrega na quarta', is_edited: true, previous_content: 'Entrega na terça')
    end

    it 'survives another replica saving a row it read before the edit' do
      echo(channel_y, text: 'Entrega na terça')
      stale = row(channel_y)
      stale.content
      edit(channel_x, 'Entrega na quarta')

      stale.update!(status: :read)

      expect(shared).to have_attributes(content: 'Entrega na quarta', processed_message_content: 'Entrega na quarta',
                                        previous_content: 'Entrega na terça')
    end

    it 'made in the dashboard survives its own echo in every inbox' do
      echo(channel_y, text: 'Entrega na terça')
      sent.reload.update!(content: 'Entrega **hoje**', is_edited: true, previous_content: 'Entrega na terça')

      edit(channel_y, 'Entrega *hoje*')
      edit(channel_x, 'Entrega *hoje*')

      expect([row(channel_x), row(channel_y)].map { |message| message.slice(:content, :is_edited, :previous_content).values })
        .to all(eq(['Entrega **hoje**', true, 'Entrega na terça']))
    end

    it 'the provider refused leaves no replica marked as edited' do
      echo(channel_y, text: 'Entrega na terça')
      sent.reload.update!(content: 'Entrega hoje', is_edited: true, previous_content: 'Entrega na terça')
      sent.update!(content: 'Entrega na terça', is_edited: false, previous_content: nil)
      echo(channels[2], text: 'Entrega na terça')

      expect([channel_y, channels[2]].map { |channel| row(channel).slice(:content, :is_edited, :previous_content).values })
        .to all(satisfy { |content, edited, previous| content == 'Entrega na terça' && edited.blank? && previous.nil? })
    end

    # MessagesController#edit_message_on_channel tells a first edit from a later one by it.
    it 'of a message with no text before it leaves that as it was' do
      sent.reload.update!(content: nil)
      sent.update!(content: 'legenda', is_edited: true, previous_content: nil)

      expect(sent.reload.previous_content).to be_nil
      echo(channel_y)
      expect(row(channel_y).is_edited).to be(true)
    end
  end

  # The other rows are written without callbacks, so nothing else would index them again.
  describe 'the search index' do
    let(:indexed) { [] }
    let!(:sent) { reply('Entrega na terça').tap { |message| confirm(message) } }

    before do
      echo(channel_y, text: 'Entrega na terça')
      allow(ChatwootApp).to receive(:advanced_search_allowed?).and_return(true)
      account.enable_features!('advanced_search_indexing')
      ids = indexed
      allow_any_instance_of(Message).to receive(:reindex_for_search) { |message| ids << message.id } # rubocop:disable RSpec/AnyInstance
    end

    it 'takes the row of every replica again when the reply is edited' do
      edit(channel_x, 'Entrega na quarta')

      expect(indexed).to contain_exactly(sent.id, row(channel_y).id)
    end

    it 'takes the row of every replica again when the reply is deleted in the dashboard' do
      row(channel_x).update!(content: I18n.t('conversations.messages.deleted'), content_attributes: { deleted: true })

      expect(indexed).to contain_exactly(sent.id, row(channel_y).id)
    end

    it 'leaves the rows of an account that does not index alone' do
      allow(ChatwootApp).to receive(:advanced_search_allowed?).and_return(false)

      edit(channel_x, 'Entrega na quarta')

      expect(indexed).to be_empty
    end
  end

  describe 'a deletion' do
    it 'heard by one inbox is written once in each of the others' do
      confirm(reply)
      channels.drop(1).each { |channel| echo(channel) }

      before = row(channels[2]).updated_at
      seen = announcements { revoke(channel_y) }

      expect(row(channels[2]).updated_at).to be > before
      expect(channels.map { |channel| row(channel).deleted_by_contact }).to all(be(true))
      expect(seen).to eq(channels.to_h { |channel| [row(channel).id, 1] })
    end

    # The record of a message edited before the group moved to replicas holds only its text.
    it 'keeps the text before an edit the shared content does not know of' do
      channels.first(2).each { |channel| receive_message(channel, 'THEIRS', text: 'dois') }
      theirs = Message.where(source_id: 'THEIRS').order(:id).to_a
      theirs.each { |message| message.update_columns(content_attributes: message.content_attributes.merge(is_edited: true, previous_content: 'um')) } # rubocop:disable Rails/SkipsModelValidations

      revoke(channel_x, 'THEIRS')

      expect(theirs.map(&:reload)).to all(have_attributes(is_edited: true, previous_content: 'um', deleted_by_contact: true))
    end

    # A Baileys inbox applies an edit that was on its way when the message was deleted.
    it 'is not undone by an edit that arrives after it, before or after the row was told' do
      confirm(reply)
      echo(channel_y)
      stale = row(channel_y)
      Current.user = agent
      Message.find_by!(source_id: id, inbox: channel_x.inbox).update!(content: 'apagada', content_attributes: { deleted: true })
      Current.reset
      told = row(channel_y)

      [stale, told].each { |late| late.update!(content: 'editada', is_edited: true, previous_content: 'Resposta', edited_at: 1_000_000) }

      expect(shared).to have_attributes(content: 'apagada', edited_at: nil, previous_content: nil)
      expect(channels.first(2).map { |channel| row(channel) }).to all(have_attributes(content: 'apagada', deleted: true, is_edited: nil))
      expect(row(channel_y).read_attribute(:content)).to be_nil
    end

    it "is not also the contact's when another inbox hears the account's own revoke" do
      confirm(reply)
      channels.drop(1).each { |channel| echo(channel) }
      revoke(channel_y)
      revoke(channel_x, by: 'self')
      revoke(channels[2])

      expect(channels.map { |channel| row(channel).content_attributes.slice('deleted', 'deleted_by_contact') }).to all(eq('deleted' => true))
    end

    it 'of the reply by a person in the dashboard reaches the other replicas, file included' do
      sent = reply
      attach(sent, 'um')
      confirm(sent)
      echo(channel_y)
      row(channel_y).update!(translations: { 'en' => 'Answer' })
      Current.user = agent

      mine = row(channel_x)
      mine.update!(content: I18n.t('conversations.messages.deleted'), content_attributes: { deleted: true })
      mine.attachments.destroy_all

      other = row(channel_y)
      expect(other).to be_deleted
      expect(other.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(other.attachments).to be_empty
      expect(other.content_attributes).to eq('deleted' => true, Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR => channel_x.inbox.id)
      expect(other.group_message_content_id).to eq(mine.reload.group_message_content_id).and be_present
    end

    it "from the phone keeps the mark of the account's number that wrote the message" do
      confirm(reply)
      echo(channel_y)

      revoke(channel_y, by: 'self')

      expect(row(channel_y)).to be_deleted
      expect(row(channel_y)).to be_account_echo
    end

    it 'leaves no file, not even the one a later delivery brings' do
      confirm(reply)
      revoke(channel_x, by: 'self')
      late = build(:message, account: account, inbox: channel_y.inbox, conversation: replica(channel_y), message_type: :incoming,
                             sender: replica(channel_y).contact, source_id: id, content: 'Resposta')
      late.attachments.build(account_id: account.id, file_type: :image,
                             file: { io: StringIO.new('um'), filename: 'foto.png', content_type: 'image/png' })
      late.save!

      expect(row(channel_y)).to be_deleted
      expect(row(channel_y).attachments).to be_empty
      expect(shared.attachments_message_id).to be_nil
    end

    it 'is there from the start in a replica that receives the message after it' do
      confirm(reply)
      revoke(channel_x, by: 'self')
      receive_message(channel_x, 'THEIRS', text: 'da Ana')
      revoke(channel_x, 'THEIRS')

      echo(channel_y)
      receive_message(channel_y, 'THEIRS', text: 'da Ana')

      expect(row(channel_y)).to be_deleted
      expect(channel_y.inbox.messages.find_by!(source_id: 'THEIRS').deleted_by_contact).to be(true)
    end
  end
end
