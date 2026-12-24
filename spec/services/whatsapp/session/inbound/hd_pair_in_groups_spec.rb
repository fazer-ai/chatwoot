require 'rails_helper'

# A photo or video sent in HD into a WhatsApp group two of the account's inboxes (X and Y) are in: two
# messages on the wire, delivered to each number in any order, and one message with one file in each replica.
RSpec.describe Whatsapp::Session::Inbound::HdPair do
  include_context 'with HD copies delivered to two inboxes of a group'

  [%i[standard hd], %i[hd standard]].each do |order|
    context "with the #{order.first} copy first" do
      let(:copies) { order.map { |copy| public_send(copy) } }

      it 'files one message with the HD file in each inbox' do
        channels.each { |channel| deliver(channel, *copies) }

        expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SDHD']]))
        expect([inbox_x, inbox_y].flat_map { |inbox| rows(inbox).map(&:source_id) }).to all(eq(copies.first.id))
      end

      it "files one message for a photo sent from an inbox's own phone" do
        channels.each { |channel| deliver(channel, *copies.map { |copy| from_x(channel, copy) }) }

        expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SDHD']]))
        expect([inbox_x, inbox_y].map { |inbox| rows(inbox).sole.message_type }).to eq(%w[outgoing incoming])
      end

      it 'shows the HD file in both inboxes when each received only one copy' do
        deliver(channel_x, copies.first)
        deliver(channel_y, copies.last)

        expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SDHD']]))
        expect(rows(inbox_x).sole.group_message_content_id).to eq(rows(inbox_y).sole.group_message_content_id)
      end

      it 'takes the caption of the standard copy in both inboxes, whichever received it' do
        captioned = standard.with(content: standard.content.with(caption: 'olha isso'))
        copies.map! { |copy| copy.id == standard.id ? captioned : copy }
        deliver(channel_x, copies.first)

        told = updates { receive_message(channel_y, copies.last) }

        expect([inbox_x, inbox_y].map { |inbox| rows(inbox).sole.content }).to all(eq('olha isso'))
        expect(told).to include(rows(inbox_x).sole.id) if copies.last == captioned
      end

      it 'unmarks the inbox whose copy was lost when the other copy reaches another inbox' do
        lost, good = copies
        receive_message(channel_x, without_file(lost))
        media_failed(channel_x, lost.id)
        expect(rows(inbox_x).sole.is_unsupported).to be(true)

        deliver(channel_y, good)

        expect([shown(inbox_x), shown(inbox_y)]).to all(eq([["file of #{good.id}"]]))
        expect(rows(inbox_x).sole.is_unsupported).to be_blank
      end

      it 'joins the copies of a contact WhatsApp named by phone in one and by LID in the other' do
        create(:contact, account: account, identifier: "#{ana.lid}@lid", phone_number: "+#{ana.phone}")
        messages = [copies.first.with(sender: ana.with(phone: nil)), copies.last.with(sender: ana.with(lid: nil))]
        channels.each { |channel| deliver(channel, *messages) }
        expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SDHD']]))

        apart = [standard, hd].map { |copy| copy.with(id: "2#{copy.id}") }
        apart[1] = apart[1].with(association: model::Association.new(kind: 'hd_copy', parent_id: apart[0].id))
        deliver(channel_x, apart.first.with(sender: ana.with(phone: nil)))
        deliver(channel_y, apart.last.with(sender: ana.with(lid: nil)))
        expect([shown(inbox_x), shown(inbox_y)].map(&:last)).to all(eq(['file of 23EB0SDHD']))
      end

      it 'changes nothing when the copies are delivered again' do
        channels.each { |channel| deliver(channel, *copies) }
        before = [inbox_x, inbox_y].map { |inbox| rows(inbox).map(&:id) }

        expect { channels.each { |channel| receive_message(channel, standard) && receive_message(channel, hd) } }
          .not_to have_enqueued_job(Whatsapp::Session::MediaFetchJob)

        expect([inbox_x, inbox_y].map { |inbox| rows(inbox).map(&:id) }).to eq(before)
      end

      2.times do |lost|
        it "shows the file of the other copy when the #{order[lost]} one cannot be downloaded" do
          unavailable.replace([copies[lost].id])

          channels.each { |channel| deliver(channel, *copies) }

          expect([shown(inbox_x), shown(inbox_y)]).to all(eq([["file of #{copies[1 - lost].id}"]]))
          expect([inbox_x, inbox_y].map { |inbox| rows(inbox).sole.is_unsupported }).to all(be_blank)
        end
      end

      it 'unmarks both inboxes when the lost copy is reported before the good one arrives' do
        lost, good = copies
        channels.each do |channel|
          receive_message(channel, without_file(lost))
          media_failed(channel, lost.id)
        end
        expect([inbox_x, inbox_y].map { |inbox| rows(inbox).sole.is_unsupported }).to all(be(true))

        deliver(channel_x, good)

        expect([shown(inbox_x), shown(inbox_y)]).to all(eq([["file of #{good.id}"]]))
        expect([inbox_x, inbox_y].map { |inbox| rows(inbox).sole.is_unsupported }).to all(be_blank)
      end

      it 'answers for the id of either copy' do
        channels.each { |channel| deliver(channel, *copies) }
        shared, row = [inbox_x, inbox_y].map { |inbox| rows(inbox).sole }

        [standard.id, hd.id].each_with_index do |id, index|
          dispatch(channel_y, model::Events::MessageEdited.new(chat: group, message_id: id, timestamp: now + index,
                                                               content: model::Content::Text.new(body: "legenda #{index}")))
          expect([shared, row].map { |message| Message.find(message.id).content }).to all(eq("legenda #{index}"))

          reaction = model::Events::MessageReaction.new(id: "R#{index}", chat: group, sender: bruno, from_me: false, target_id: id,
                                                        emoji: '👍', timestamp: now + index)
          dispatch(channel_y, reaction)
          expect(Message.where(inbox: inbox_y).find_by(source_id: "R#{index}")).to have_attributes(in_reply_to: row.id, content: '👍')

          reply = model::InboundMessage.new(id: "Q#{index}", chat: group, sender: bruno, from_me: false, timestamp: now, quoted_id: id,
                                            content: model::Content::Text.new(body: 'linda'))
          receive_message(channel_y, reply)
          expect(Message.find_by(source_id: "Q#{index}").in_reply_to).to eq(row.id)

          dispatch(channel_y, reaction.with(id: "RR#{index}", emoji: '', timestamp: now + index + 10))
          expect(Message.where(inbox: inbox_y).find_by(source_id: "R#{index}")).to be_deleted
        end
      end

      it 'does not bring back the caption an edit took off' do
        captioned = standard.with(content: standard.content.with(caption: 'olha isso'))
        deliver(channel_x, hd)
        GroupMessageContent.sole.update!(content: nil, previous_content: 'olha isso', edited_at: now)

        deliver(channel_y, captioned)

        expect([inbox_x, inbox_y].map { |inbox| rows(inbox).sole.content }).to all(be_blank)
      end

      it 'moves a photo sent from the phone forward on a receipt for either copy' do
        deliver(channel_x, *copies.map { |copy| from_x(channel_x, copy) })

        dispatch(channel_x, model::Events::MessageReceipt.new(chat: group, message_ids: [copies.last.id], type: 'read', timestamp: now))

        expect(rows(inbox_x).sole).to be_read
      end

      it 'marks the message deleted in both inboxes when its sender deletes either copy' do
        channels.each { |channel| deliver(channel, *copies) }

        dispatch(channel_x,
                 model::Events::MessageRevoked.new(chat: group, message_id: copies.last.id, sender: ana, by: 'contact', message_author: ana))

        expect([inbox_x, inbox_y].map { |inbox| rows(inbox).sole.deleted_by_contact }).to all(be(true))
      end

      it 'takes both copies back on WhatsApp when an agent deletes a photo the phone sent' do
        deliver(channel_x, *copies.map { |copy| from_x(channel_x, copy) })

        expect(described_class.unrevoked_ids(inbox_x, rows(inbox_x).sole.source_id)).to contain_exactly(standard.id, hd.id)
      end
    end
  end

  describe 'the downloads' do
    it 'keeps the HD file whichever ends last, in whichever inbox' do
      channels.each { |channel| [standard, hd].each { |copy| receive_message(channel, copy) } }
      jobs = fetches
      expect(jobs.size).to eq(4)

      jobs.reverse_each { |job| run_fetch(job) }

      expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SDHD']]))
      expect(Attachment.count).to eq(1)
    end

    it 'keeps the HD file another inbox stored while this one was downloading the standard one' do
      channels.each { |channel| [standard, hd].each { |copy| receive_message(channel, copy) } }
      x_standard, _, _, y_hd = fetches
      during_download[standard.id] = -> { run_fetch(y_hd) }

      run_fetch(x_standard)

      expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SDHD']]))
      expect(Attachment.count).to eq(1)
    end

    it 'tells every row of the HD file that takes the place of the standard one, once' do
      channels.each { |channel| deliver(channel, standard) }

      [channel_x, channel_y].each_with_index do |channel, index|
        told = updates { deliver(channel, hd_of(standard, id: "HD#{index}")) }

        expect(told.tally).to eq(rows(inbox_x).sole.id => 1, rows(inbox_y).sole.id => 1)
      end
    end

    it "makes the row that got the file its holder before another inbox's download can look" do
      receive_message(channel_x, standard)
      row = rows(inbox_x).sole
      holder = nil

      row.with_lock do
        row.with_group_file_lock { row.attachments.create!(account: account, file_type: :image) }
        holder = GroupMessageContent.where(id: row.group_message_content_id).pick(:attachments_message_id)
      end

      expect(holder).to eq(row.id)
    end

    it 'gives the group a file again when the one it had is gone' do
      channels.each { |channel| deliver(channel, standard) }
      Attachment.sole.destroy!

      deliver(channel_y, hd)

      expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SDHD']]))
    end

    it 'shows no id of the other inbox on the file it shares' do
      deliver(channel_x, standard)
      deliver(channel_y, hd)

      [inbox_x, inbox_y].each do |inbox|
        row = rows(inbox).sole
        expect(row.push_event_data[:attachments].sole[:message_id]).to eq(row.id)
      end
    end
  end

  describe 'a message deleted meanwhile' do
    before { channels.each { |channel| deliver(channel, standard) } }

    it 'keeps the file it was showing when its sender deleted it' do
      channels.each { |channel| receive_message(channel, hd) }
      jobs = fetches
      dispatch(channel_x, model::Events::MessageRevoked.new(chat: group, message_id: standard.id, sender: ana, by: 'contact', message_author: ana))

      jobs.each { |job| run_fetch(job) }

      expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SD']]))
    end

    it 'gives the HD copy that arrives later neither a message nor its file' do
      dispatch(channel_x, model::Events::MessageRevoked.new(chat: group, message_id: standard.id, sender: ana, by: 'contact', message_author: ana))

      channels.each { |channel| deliver(channel, hd) }

      expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SD']]))
    end

    it 'attaches nothing through a row that never joined the message the account deleted' do
      rows(inbox_y).sole.destroy!
      receive_message(channel_y, standard.with(content: model::Content::Unsupported.new(reason: 'undecryptable')))
      placeholder = rows(inbox_y).sole
      expect(placeholder.is_unsupported).to be(true)
      receive_message(channel_y, hd)
      job = fetches.last
      deleted = rows(inbox_x).sole
      deleted.update!(content_attributes: { 'deleted' => true })
      deleted.attachments.destroy_all

      run_fetch(job)

      expect(Attachment.count).to eq(0)
    end

    it 'attaches nothing through a row that was not told yet of the deletion another one took' do
      receive_message(channel_y, hd)
      job = fetches.last
      rows(inbox_x).sole.update_columns(content_attributes: { 'deleted' => true }) # rubocop:disable Rails/SkipsModelValidations

      run_fetch(job)

      expect(Attachment.all.map { |attachment| attachment.file.download }).to eq(['file of 3EB0SD'])
    end
  end

  describe 'messages that are not a pair' do
    let(:claim) { hd_of(standard, id: '3EB0BRUNO', sender: bruno) }

    def shown_by_author(inbox) = rows(inbox).to_h { |row| [row.sender&.name, files(row)] }

    [true, false].each do |ana_first|
      it "never puts a participant's photo on another's message, #{ana_first ? 'after' : 'before'} it" do
        messages = ana_first ? [standard, claim] : [claim, standard]

        channels.each { |channel| deliver(channel, *messages) }

        expect([inbox_x, inbox_y].map { |inbox| shown_by_author(inbox) })
          .to all(eq('Ana Souza' => ['file of 3EB0SD'], 'Bruno Lima' => ['file of 3EB0BRUNO']))
        expect(rows(inbox_x).map(&:group_message_content_id)).to match_array(rows(inbox_y).map(&:group_message_content_id))
      end

      it "keeps them apart when each reached one inbox, the claim #{ana_first ? 'second' : 'first'}" do
        deliveries = [[channel_x, standard], [channel_y, claim]]
        (ana_first ? deliveries : deliveries.reverse).each { |channel, message| deliver(channel, message) }

        expect(shown(inbox_x)).to eq([['file of 3EB0SD']])
        expect(shown(inbox_y)).to eq([['file of 3EB0BRUNO']])
      end
    end

    it 'joins the standard copy to the HD one another participant claimed too' do
      channels.each { |channel| deliver(channel, hd, claim, standard) }

      expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SDHD'], ['file of 3EB0BRUNO']]))
    end

    it 'keeps them apart when an inbox received the claiming photo without its claim' do
      deliver(channel_y, claim.with(association: nil))
      deliver(channel_x, claim)
      channels.each { |channel| deliver(channel, standard) }

      expect([inbox_x, inbox_y].map { |inbox| shown_by_author(inbox) })
        .to all(eq('Ana Souza' => ['file of 3EB0SD'], 'Bruno Lima' => ['file of 3EB0BRUNO']))
    end

    it "does not let a participant claim a photo an inbox's own phone sent" do
      channels.each { |channel| deliver(channel, from_x(channel, standard), claim) }

      expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SD'], ['file of 3EB0BRUNO']]))
    end

    it 'still joins the real HD copy after another participant claimed the same photo' do
      channels.each { |channel| deliver(channel, standard, claim, hd) }

      expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SDHD'], ['file of 3EB0BRUNO']]))
    end

    it 'files in each group the photo sent there' do
      other = model::Address.group('120363049999999999')
      join_group(other)

      channels.each { |channel| deliver(channel, standard, hd_of(standard, id: 'OTHER', chat: other)) }

      expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SD'], ['file of OTHER']]))
      expect(rows(inbox_x).map(&:conversation_id).uniq.size).to eq(2)
    end

    it 'knows an account number that wrote before its inbox was connected' do
      channel_x.update_columns(phone_number: '+5541911112222') # rubocop:disable Rails/SkipsModelValidations
      deliver(channel_y, from_x(channel_y, standard))
      channel_x.update_columns(phone_number: '+5541900000001') # rubocop:disable Rails/SkipsModelValidations
      expect(rows(inbox_y).sole.content_attributes).not_to have_key(Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR)

      deliver(channel_x, from_x(channel_x, hd))

      expect([shown(inbox_x), shown(inbox_y)]).to all(eq([['file of 3EB0SDHD']]))
    end

    it "does not let a 1:1 chat's HD copy decide where a group's event lands" do
      private_chat = model::Address.phone(bruno.phone)
      deliver(channel_x, hd_of(standard, id: 'PRIVATE', chat: private_chat, sender: bruno))

      edit = model::Events::MessageEdited.new(chat: group, message_id: standard.id, timestamp: now,
                                              content: model::Content::Text.new(body: 'do grupo'))

      expect(dispatch(channel_x, edit)).to eq(:deferred)
      expect(rows(inbox_x).sole.content).to be_blank
    end
  end
end
