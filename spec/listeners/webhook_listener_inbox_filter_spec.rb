require 'rails_helper'

# An account webhook set to one inbox used to filter only the events whose payload carries a
# top-level `inbox` key, so conversation, typing and inbox events of every other inbox still
# reached it (#1125).
describe WebhookListener do
  let(:listener) { described_class.instance }
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:other_inbox) { create(:inbox, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }
  let(:events) { Webhook::ALLOWED_WEBHOOK_EVENTS }
  let!(:own_webhook) { create(:webhook, account: account, inbox: inbox, url: 'https://own.example.com', subscriptions: events) }
  let!(:other_webhook) { create(:webhook, account: account, inbox: other_inbox, url: 'https://other.example.com', subscriptions: events) }
  let!(:all_inboxes_webhook) { create(:webhook, account: account, url: 'https://all.example.com', subscriptions: events) }

  def delivered_urls
    enqueued_jobs.select { |job| job['job_class'] == 'WebhookJob' }.map { |job| job['arguments'].first }
  end

  def deliveries_for(event_name, **data)
    clear_enqueued_jobs
    listener.public_send(event_name, Events::Base.new(event_name, Time.zone.now, **data))
    delivered_urls
  end

  it 'sends conversation events only to the webhooks of the conversation inbox' do
    expect(deliveries_for(:conversation_created, conversation: conversation))
      .to contain_exactly(own_webhook.url, all_inboxes_webhook.url)
    expect(deliveries_for(:conversation_status_changed, conversation: conversation, changed_attributes: { status: %w[open resolved] }))
      .to contain_exactly(own_webhook.url, all_inboxes_webhook.url)
    expect(deliveries_for(:conversation_updated, conversation: conversation, changed_attributes: { priority: [nil, 'high'] }))
      .to contain_exactly(own_webhook.url, all_inboxes_webhook.url)
  end

  it 'sends typing and recording events only to the webhooks of the conversation inbox' do
    user = create(:user, account: account)

    expect(deliveries_for(:conversation_typing_on, conversation: conversation, user: user, is_private: false))
      .to contain_exactly(own_webhook.url, all_inboxes_webhook.url)
    expect(deliveries_for(:conversation_recording, conversation: conversation, user: user, is_private: false))
      .to contain_exactly(own_webhook.url, all_inboxes_webhook.url)
  end

  it 'sends inbox events only to the webhooks of that inbox' do
    expect(deliveries_for(:inbox_updated, inbox: inbox, changed_attributes: { name: %w[old new] }))
      .to contain_exactly(own_webhook.url, all_inboxes_webhook.url)
  end

  it 'still filters message events by the message inbox' do
    message = create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming)

    # message_created, then message_incoming, each to the two eligible webhooks
    expect(deliveries_for(:message_created, message: message))
      .to contain_exactly(own_webhook.url, all_inboxes_webhook.url, own_webhook.url, all_inboxes_webhook.url)
  end

  # Declared in #1125: an event that belongs to no inbox is not about another inbox, so a webhook
  # set to an inbox keeps receiving it when it subscribed to it.
  it 'sends events that belong to no inbox to every subscribed webhook' do
    contact = create(:contact, account: account)

    expect(deliveries_for(:contact_created, contact: contact))
      .to contain_exactly(own_webhook.url, other_webhook.url, all_inboxes_webhook.url)
  end
end
