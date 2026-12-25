require 'rails_helper'

# The two copies of a photo or video sent in HD when an imported history brings one of them, or both. Its
# messages come without their files, which the inbox's drain asks for by message id.
RSpec.describe Whatsapp::Session::Inbound::HdPair do
  include_context 'with HD copies delivered to two inboxes of a group'

  def import(channel, *messages)
    messages = messages.map { |message| without_file(message) }
    Whatsapp::Session::Inbound::HistoryImporter.new(channel: channel, messages: messages).perform
  end

  def drain = perform_enqueued_jobs(only: Whatsapp::Session::HistoryMediaJob)

  def import_and_drain(channel, *messages)
    import(channel, *messages)
    drain
  end

  orders = [%i[standard hd], %i[hd standard]]

  { 'a 1:1 chat' => -> { Whatsapp::Session::Model::Address.phone('5541999990000') },
    'a group' => -> { Whatsapp::Session::Model::Address.group('120363041234567890') } }.each do |place, address|
    context "with #{place}" do
      let(:standard) { photo('3EB0SD', chat: address.call) }

      orders.each do |order|
        context "with the #{order.first} copy first" do
          let(:copies) { order.map { |copy| public_send(copy) } }

          it 'files one message with the HD file from one slice' do
            import_and_drain(channel_x, *copies)

            expect(shown(inbox_x)).to eq([['file of 3EB0SDHD']])
            expect(rows(inbox_x).sole).to have_attributes(is_unsupported: nil)
          end

          it 'files one message with the HD file from two slices, their files fetched in between or not' do
            other = photo('3EB0OTHER', chat: address.call)
            import_and_drain(channel_x, copies.first)
            import(channel_x, copies.first.id == standard.id ? other : hd_of(other))
            import(channel_x, copies.last)
            import(channel_x, copies.first.id == standard.id ? hd_of(other) : other)
            drain

            expect(shown(inbox_x)).to eq([['file of 3EB0SDHD'], ['file of 3EB0OTHERHD']])
          end

          it 'joins the copy that arrives live to the one the history brought' do
            import_and_drain(channel_x, copies.first)
            deliver(channel_x, copies.last)

            expect(shown(inbox_x)).to eq([['file of 3EB0SDHD']])
          end

          it 'joins the copy that arrives live before the drain got to the one the history brought' do
            import(channel_x, copies.first)
            deliver(channel_x, copies.last)
            drain

            expect(shown(inbox_x)).to eq([['file of 3EB0SDHD']])
          end

          it 'joins the copy the history brings to the one that arrived live' do
            deliver(channel_x, copies.first)
            import_and_drain(channel_x, copies.last)

            expect(shown(inbox_x)).to eq([['file of 3EB0SDHD']])
          end

          it 'adds nothing when the history is loaded again' do
            import_and_drain(channel_x, *copies)
            before = rows(inbox_x).map(&:id)

            [copies, copies.reverse, [standard], [hd]].each { |slice| import_and_drain(channel_x, *slice) }

            expect(rows(inbox_x).map(&:id)).to eq(before)
            expect(shown(inbox_x)).to eq([['file of 3EB0SDHD']])
          end

          it 'shows the file of the copy that has one when the other cannot be downloaded' do
            unavailable.replace([hd.id])
            import_and_drain(channel_x, *copies)

            expect(shown(inbox_x)).to eq([['file of 3EB0SD']])
            expect(rows(inbox_x).sole).to have_attributes(is_unsupported: nil)
          end

          it 'files one message for a photo sent from the phone' do
            import_and_drain(channel_x, *copies.map { |copy| from_x(channel_x, copy) })

            expect(shown(inbox_x)).to eq([['file of 3EB0SDHD']])
            expect(rows(inbox_x).sole).to be_outgoing
          end
        end
      end
    end
  end

  it 'opens no conversation for the second copy of a photo in a chat whose conversation was resolved' do
    standard_copy = photo('3EB0SD', chat: model::Address.phone(ana.phone))
    deliver(channel_x, standard_copy)
    conversation = rows(inbox_x).sole.conversation.tap(&:resolved!)

    expect { import_and_drain(channel_x, hd_of(standard_copy)) }.not_to(change(Conversation, :count))

    expect(conversation.reload).to be_resolved
  end

  it 'asks for nothing while the operator keeps the history files off' do
    channel_x.update!(provider_config: channel_x.provider_config.merge('history_media_fetch' => false))
    deliver(channel_x, standard)
    import_and_drain(channel_x, hd)

    expect(shown(inbox_x)).to eq([['file of 3EB0SD']])
  end

  it 'finds the standard copy again after the pair was forgotten, when the history brings both' do
    import_and_drain(channel_x, hd, standard)
    Redis::Alfred.delete(described_class.kept_key(inbox_x, standard.id, chat: group))

    import_and_drain(channel_x, standard, hd)

    expect(shown(inbox_x)).to eq([['file of 3EB0SDHD']])
  end

  it 'downloads only the HD file of a pair' do
    import_and_drain(channel_x, standard, hd)

    expect(downloaded).to eq([hd.id])
  end

  it 'does not ask again for a copy the phone no longer has' do
    unavailable.replace([hd.id])
    import_and_drain(channel_x, standard, hd)

    expect { Whatsapp::Session::HistoryMedia.enqueue(rows(inbox_x).sole) }.not_to have_enqueued_job(Whatsapp::Session::MediaFetchJob)
    expect(downloaded).to contain_exactly(standard.id, hd.id)
  end

  it 'files one message in each inbox when the history of both brings the pair' do
    import_and_drain(channel_x, standard, hd)
    import_and_drain(channel_y, hd, standard)

    expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SDHD']]))
    expect(Attachment.count).to eq(1)
  end

  it "gives the HD file to every inbox when each inbox's history brought the copies in another order" do
    import(channel_x, standard)
    import(channel_y, hd)
    drain

    expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SDHD']]))
    expect([inbox_x, inbox_y].map { |inbox| rows(inbox).sole.is_unsupported }).to all(be_blank)
  end

  it 'keeps the caption one inbox imports on a photo another received in HD without it' do
    captioned = standard.with(content: standard.content.with(caption: 'olha isso'))
    deliver(channel_y, hd)

    told = updates { import_and_drain(channel_x, captioned) }

    expect([inbox_x, inbox_y].map { |inbox| rows(inbox).sole.content }).to all(eq('olha isso'))
    expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SDHD']]))
    expect(told).to include(rows(inbox_y).sole.id)
  end

  # Filed before the row said which its standard copy is, or by the Baileys provider, which never says.
  describe 'an old message that holds only the HD copy' do
    def purge(&) = perform_enqueued_jobs(only: [ActiveStorage::PurgeJob], &)

    { 'a 1:1 chat' => -> { Whatsapp::Session::Model::Address.phone('5541999990000') },
      'a group' => -> { Whatsapp::Session::Model::Address.group('120363041234567890') } }.each do |place, address|
      context "with #{place}" do
        let(:standard) { photo('3EB0SD', chat: address.call, caption: 'olha isso') }
        let(:row) { rows(inbox_x).sole }
        let!(:blob) do
          deliver(channel_x, hd.with(association: nil, content: hd.content.with(caption: nil)))
          row.attachments.sole.file.blob
        end

        orders.each do |order|
          it "keeps its file when a history brings both copies, the #{order.first} one first" do
            purge { import_and_drain(channel_x, *order.map { |copy| public_send(copy) }) }

            expect(shown(inbox_x)).to eq([['file of 3EB0SDHD']])
            expect(ActiveStorage::Blob.exists?(blob.id)).to be(true)
            expect(rows(inbox_x).sole.content).to eq('olha isso')
          end
        end

        it 'keeps its file when both copies are delivered again' do
          purge { deliver(channel_x, hd, standard) }

          expect(shown(inbox_x)).to eq([['file of 3EB0SDHD']])
          expect(downloaded).not_to include(standard.id)
        end

        it 'keeps an HD file when another HD copy of the same photo comes before the standard one' do
          purge do
            import_and_drain(channel_x, hd)
            deliver(channel_x, hd_of(standard, id: '3EB0OTHERHD'), standard)
          end

          expect(shown(inbox_x)).to eq([['file of 3EB0OTHERHD']])
        end
      end
    end
  end

  it 'gives the file of the standard copy to an inbox that only imported the HD one and lost it' do
    unavailable.replace([hd.id])
    import_and_drain(channel_x, hd)
    expect(rows(inbox_x).sole.is_unsupported).to be(true)

    deliver(channel_y, standard)

    expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SD']]))
    expect(rows(inbox_x).sole.is_unsupported).to be_blank
  end

  it 'attaches nothing to a message the account deleted before an inbox that imported it got the file' do
    import(channel_y, standard)
    receive_message(channel_x, standard)
    rows(inbox_x).sole.update!(content_attributes: { 'deleted' => true })

    told = updates { drain }

    expect(downloaded).not_to be_empty
    expect(Attachment.count).to eq(0)
    expect(told).not_to include(rows(inbox_x).sole.id)
  end

  it 'gives the file to the other inboxes while one of them is being deleted' do
    unavailable.replace([standard.id])
    import_and_drain(channel_x, standard)
    gone = create(:conversation, account: account, contact: rows(inbox_x).sole.conversation.contact)
    gone.contact_inbox.delete
    unavailable.clear

    deliver(channel_y, standard)

    expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SD']]))
  end

  it 'asks for the copy that joins while the file of the other one downloads' do
    import(channel_x, standard)
    during_download[standard.id] = -> { import(channel_x, hd) }
    drain

    expect(shown(inbox_x)).to eq([['file of 3EB0SDHD']])
  end

  describe 'an HD file the history brought while the operator kept the files off' do
    before do
      channel_x.update!(provider_config: channel_x.provider_config.merge('history_media_fetch' => false))
      deliver(channel_x, standard)
      import(channel_x, hd)
    end

    it 'comes when the option is turned on' do
      channel_x.update!(provider_config: channel_x.provider_config.merge('history_media_fetch' => true))
      Whatsapp::Session::HistoryMedia.requeue(channel_x.reload.inbox)
      drain

      expect(shown(inbox_x)).to eq([['file of 3EB0SDHD']])
    end

    it "comes when the conversation's files are asked for" do
      Whatsapp::Session::ConversationHistoryMediaJob.perform_now(rows(inbox_x).sole.conversation)

      expect(shown(inbox_x)).to eq([['file of 3EB0SDHD']])
    end
  end

  it 'gives the HD file one inbox imports to the one that already shows the standard one' do
    import_and_drain(channel_x, standard)
    import_and_drain(channel_y, hd)

    expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SDHD']]))
  end

  [true, false].each do |ana_first|
    it "keeps apart a photo another participant claims, #{ana_first ? 'after' : 'before'} it" do
      messages = [standard, hd_of(standard, id: '3EB0BRUNO', sender: bruno)]
      messages.reverse! unless ana_first

      channels.each { |channel| import_and_drain(channel, *messages) }

      expect([inbox_x, inbox_y].map { |inbox| rows(inbox).to_h { |row| [row.sender.name, files(row)] } })
        .to all(eq('Ana Souza' => ['file of 3EB0SD'], 'Bruno Lima' => ['file of 3EB0BRUNO']))
    end
  end

  describe 'the button that fetches one message' do
    it 'asks for both files of a pair' do
      channel_x.update!(provider_config: channel_x.provider_config.merge('history_media_fetch' => false))
      import(channel_x, standard, hd)

      expect { Whatsapp::Session::HistoryMedia.enqueue(rows(inbox_x).sole) }
        .to have_enqueued_job(Whatsapp::Session::MediaFetchJob).exactly(:twice)
      fetch_files

      expect(shown(inbox_x)).to eq([['file of 3EB0SDHD']])
    end
  end
end
