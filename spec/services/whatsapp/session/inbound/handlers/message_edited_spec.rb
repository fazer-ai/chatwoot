require 'rails_helper'

RSpec.describe Whatsapp::Session::Inbound::Handlers::MessageEdited do
  subject(:dispatch) { Whatsapp::Session::Inbound::Dispatcher.dispatch(channel, event) }

  let(:channel) { create(:channel_whatsapp, provider: 'native', validate_provider_config: false, sync_templates: false) }
  let(:inbox) { channel.inbox }
  let(:model) { Whatsapp::Session::Model }
  let(:conversation) { create(:conversation, inbox: inbox, account: channel.account) }
  let(:message) do
    create(:message, conversation: conversation, inbox: inbox, account: channel.account,
                     content: 'oi', source_id: '3EB0AAAA0001')
  end
  let(:event) do
    model::Event.build(
      model::Events::MessageEdited.new(
        chat: model::Address.phone('5541999990000'), message_id: message.source_id,
        content: model::Content::Text.new(body: 'oi, corrigido')
      )
    )
  end

  it 'replaces the content and keeps the original' do
    expect(dispatch).to eq(:handled)

    expect(message.reload.content).to eq('oi, corrigido')
    expect(message.is_edited).to be(true)
    expect(message.previous_content).to eq('oi')
  end

  # An agent's edit leaves as WhatsApp formatting and Channel::Whatsapp#edit_message writes that
  # text down (Whatsapp::OwnEditEcho). A provider that echoes API edits sends it back, and applying it
  # would replace the stored markdown with its own rendering and announce the edit a second time.
  context 'when the provider echoes an agent edit' do
    let(:edit_event) do
      lambda do |body, timestamp = nil|
        model::Event.build(
          model::Events::MessageEdited.new(
            chat: model::Address.phone('5541999990000'), message_id: message.source_id,
            content: model::Content::Text.new(body: body), timestamp: timestamp
          )
        )
      end
    end

    before { message.update!(message_type: :outgoing, content: 'oi') }

    def agent_edit(markdown)
      message.update!(content: markdown, is_edited: true, previous_content: 'oi')
      Whatsapp::OwnEditEcho.record(message, Messages::MarkdownRendererService.new(markdown, 'Channel::Whatsapp').render)
    end

    it 'keeps the stored markdown' do
      agent_edit("**Olá**\\\nsegunda")

      expect(described_class.new(channel: channel, event: edit_event.call("*Olá*\nsegunda")).perform).to eq(:ignored)
      expect(message.reload.content).to eq("**Olá**\\\nsegunda")
      expect(message.previous_content).to eq('oi')
      expect(message.content_attributes[Whatsapp::OwnEditEcho::KEY]).to eq([])
    end

    it 'keeps the latest markdown when two edits are echoed after both were saved' do
      agent_edit('**First**')
      agent_edit('**Second**')

      expect(described_class.new(channel: channel, event: edit_event.call('*First*')).perform).to eq(:ignored)
      expect(described_class.new(channel: channel, event: edit_event.call('*Second*')).perform).to eq(:ignored)
      expect(message.reload.content).to eq('**Second**')
    end

    it 'still refuses an older echo after the newer one was skipped' do
      agent_edit('**First**')
      agent_edit('**Second**')

      described_class.new(channel: channel, event: edit_event.call('*Second*', 1_755_440_002_000)).perform
      expect(message.reload.edited_at).to eq(1_755_440_002_000)
      message.update!(content_attributes: message.content_attributes.merge(Whatsapp::OwnEditEcho::KEY => ['*Elsewhere*']))

      expect(described_class.new(channel: channel, event: edit_event.call('*First*', 1_755_440_001_000)).perform).to eq(:ignored)
      expect(message.reload.content).to eq('**Second**')
    end

    # An edit made on the phone is not one we sent, even when its text renders the same as the
    # body stored for it.
    it 'applies an edit made on the phone' do
      message.update!(content: '+ 50', is_edited: true, previous_content: 'oi')

      expect(described_class.new(channel: channel, event: edit_event.call('- 50')).perform).to eq(:handled)
      expect(message.reload.content).to eq('- 50')
    end

    it 'applies a phone edit while the echo of an agent edit is still pending' do
      agent_edit('**First**')

      expect(described_class.new(channel: channel, event: edit_event.call('do celular')).perform).to eq(:handled)
      expect(message.reload.content).to eq('do celular')
      expect(message.content_attributes[Whatsapp::OwnEditEcho::KEY]).to eq(['*First*'])
    end
  end

  # Two edits of one message, delivered the wrong way round. The provider's own clock is
  # what orders them, since arrival is the thing that is out of order.
  it 'refuses an edit older than the one already applied' do
    newer = model::Events::MessageEdited.new(
      chat: model::Address.phone('5541999990000'), message_id: message.source_id,
      content: model::Content::Text.new(body: 'a segunda'), timestamp: 1_755_440_002_000
    )
    older = newer.with(content: model::Content::Text.new(body: 'a primeira'), timestamp: 1_755_440_001_000)

    expect(described_class.new(channel: channel, event: model::Event.build(newer)).perform).to eq(:handled)
    expect(described_class.new(channel: channel, event: model::Event.build(older)).perform).to eq(:ignored)

    expect(message.reload.content).to eq('a segunda')
  end

  # Nobody edits a message they have deleted for everyone, so this only happens when the
  # two arrive out of order. Applying it would put the text back on a bubble WhatsApp has
  # already taken off the contact's phone.
  it 'refuses an edit for a message that was revoked' do
    message.update!(content_attributes: message.content_attributes.merge('deleted' => true))

    expect(dispatch).to eq(:ignored)
    expect(message.reload.is_edited).to be_nil
  end

  # The connector publishes a correction whose new body it cannot render with the
  # unsupported placeholder rather than holding it back (PROTOCOL.md, connector #402). It
  # says the message was corrected into something nobody here can show, not what it says
  # now, so the readable body the bubble has stays.
  %w[unknown_type empty].each do |reason|
    it "keeps the bubble it has for an edit published as unsupported (#{reason})" do
      unsupported = event.payload.with(content: model::Content::Unsupported.new(reason: reason))

      expect(described_class.new(channel: channel, event: model::Event.build(unsupported)).perform).to eq(:ignored)

      expect(message.reload.content).to eq('oi')
      expect(message.is_edited).to be_nil
    end
  end

  it 'refuses an edit for a message the contact revoked' do
    message.update!(content_attributes: message.content_attributes.merge('deleted_by_contact' => true))

    expect(dispatch).to eq(:ignored)
    expect(message.reload.content).to eq('oi')
  end

  # An edit is the first readable body a placeholder's row has had, so leaving the flag on
  # renders the edit as the unsupported bubble, which shows none of it. The recovery
  # marker stays: the row has a body now and is still missing what the message carried
  # around it, which only the delayed recovery has.
  it 'stops calling a placeholder unreadable once the edit gives it a body' do
    message.update!(content: nil, content_attributes: { 'is_unsupported' => true,
                                                        'unsupported_reason' => 'undecryptable' })

    expect(dispatch).to eq(:handled)

    expect(message.reload.content).to eq('oi, corrigido')
    expect(message.content_attributes).not_to have_key('is_unsupported')
    expect(message.content_attributes['unsupported_reason']).to eq('undecryptable')
  end

  # `is_unsupported` also marks media that never arrived, and a new caption is no answer
  # to bytes that are not coming: the bubble has to go on saying the attachment is not
  # coming, or the agent is left waiting for one.
  it 'leaves a media failure saying the attachment is not coming' do
    message.update_under_lock!(is_unsupported: true)

    expect(dispatch).to eq(:handled)

    expect(message.reload.content).to eq('oi, corrigido')
    expect(message.is_unsupported).to be(true)
  end

  it 'keeps the first version across a second edit' do
    dispatch
    described_class.new(
      channel: channel,
      event: model::Event.build(
        model::Events::MessageEdited.new(
          chat: model::Address.phone('5541999990000'), message_id: message.source_id,
          content: model::Content::Text.new(body: 'terceira versão')
        )
      )
    ).perform

    expect(message.reload.previous_content).to eq('oi')
    expect(message.content).to eq('terceira versão')
  end

  it 'waits for a message it has not stored yet' do
    event = model::Event.build(
      model::Events::MessageEdited.new(chat: model::Address.phone('5541999990000'), message_id: '3EB0UNKNOWN',
                                       content: model::Content::Text.new(body: 'x'))
    )

    expect(described_class.new(channel: channel, event: event).perform).to eq(:deferred)
  end

  # Removing a caption is a real edit, and dropping it left the old caption on screen
  # with no way to clear it.
  context 'when the edit clears a media caption' do
    let(:event) do
      model::Event.build(
        model::Events::MessageEdited.new(
          chat: model::Address.phone('5541999990000'), message_id: message.source_id,
          content: model::Content::Media.new(kind: 'image', mime: 'image/jpeg', caption: '')
        )
      )
    end

    it 'clears the stored caption' do
      expect(dispatch).to eq(:handled)
      expect(message.reload.content).to eq('')
    end
  end
end
