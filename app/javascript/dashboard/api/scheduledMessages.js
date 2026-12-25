/* global axios */
import ApiClient from './ApiClient';

export const buildScheduledMessagePayload = ({
  content,
  status,
  scheduledAt,
  templateParams,
  attachment,
  removeAttachment,
  holdOnReply,
} = {}) => {
  // Only a file still to be uploaded needs a form. One already uploaded goes by its signed id.
  if (!(attachment instanceof Blob)) {
    return {
      content,
      status,
      scheduled_at: scheduledAt,
      template_params: templateParams,
      attachment: attachment || undefined,
      remove_attachment: (!attachment && removeAttachment) || undefined,
      hold_on_reply: holdOnReply,
    };
  }

  const payload = new FormData();
  // An empty text or template is sent too: left out, the server keeps the one it has.
  if (typeof content === 'string') payload.append('content', content);
  if (scheduledAt) payload.append('scheduled_at', scheduledAt);
  if (status) payload.append('status', status);
  payload.append('attachment', attachment);
  if (templateParams === null) payload.append('template_params', '');
  if (holdOnReply !== undefined) {
    payload.append('hold_on_reply', holdOnReply);
  }

  return payload;
};

class ScheduledMessagesAPI extends ApiClient {
  constructor() {
    super('conversations', { accountScoped: true });
  }

  get(conversationId) {
    return axios.get(
      `${this.baseUrl()}/conversations/${conversationId}/scheduled_messages`
    );
  }

  create(conversationId, payload) {
    return axios({
      method: 'post',
      url: `${this.baseUrl()}/conversations/${conversationId}/scheduled_messages`,
      data: buildScheduledMessagePayload(payload),
    });
  }

  update(conversationId, scheduledMessageId, payload) {
    return axios({
      method: 'patch',
      url: `${this.baseUrl()}/conversations/${conversationId}/scheduled_messages/${scheduledMessageId}`,
      data: buildScheduledMessagePayload(payload),
    });
  }

  delete(conversationId, scheduledMessageId) {
    return axios.delete(
      `${this.baseUrl()}/conversations/${conversationId}/scheduled_messages/${scheduledMessageId}`
    );
  }
}

export default new ScheduledMessagesAPI();
