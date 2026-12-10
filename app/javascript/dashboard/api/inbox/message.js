/* eslint no-console: 0 */
/* global axios */
import ApiClient from '../ApiClient';

export const buildCreatePayload = ({
  message,
  isPrivate,
  contentAttributes,
  echoId,
  files,
  ccEmails = '',
  bccEmails = '',
  toEmails = '',
  subject,
  templateParams,
  isVoiceMessage = false,
  emailHtmlContent,
  forwardedAttachmentIds,
  sendAsInboxId,
}) => {
  let payload;
  if (files && files.length !== 0) {
    payload = new FormData();
    if (message) {
      payload.append('content', message);
    }
    files.forEach(file => {
      payload.append('attachments[]', file);
    });
    payload.append('private', isPrivate);
    payload.append('echo_id', echoId);
    payload.append('cc_emails', ccEmails);
    payload.append('bcc_emails', bccEmails);

    if (toEmails) {
      payload.append('to_emails', toEmails);
    }
    if (subject) {
      payload.append('subject', subject);
    }
    if (contentAttributes) {
      payload.append('content_attributes', JSON.stringify(contentAttributes));
    }
    if (isVoiceMessage) {
      payload.append('is_voice_message', true);
    }
    if (emailHtmlContent) {
      payload.append('email_html_content', emailHtmlContent);
    }
    forwardedAttachmentIds?.forEach(id => {
      payload.append('forwarded_attachment_ids[]', id);
    });
    if (sendAsInboxId) {
      payload.append('send_as_inbox_id', sendAsInboxId);
    }
  } else {
    payload = {
      content: message,
      private: isPrivate,
      echo_id: echoId,
      content_attributes: contentAttributes,
      cc_emails: ccEmails,
      bcc_emails: bccEmails,
      to_emails: toEmails,
      subject,
      template_params: templateParams,
      email_html_content: emailHtmlContent,
      forwarded_attachment_ids: forwardedAttachmentIds,
      send_as_inbox_id: sendAsInboxId,
    };
  }
  return payload;
};

class MessageApi extends ApiClient {
  constructor() {
    super('conversations', { accountScoped: true });
  }

  create({
    conversationId,
    message,
    private: isPrivate,
    contentAttributes,
    echo_id: echoId,
    files,
    ccEmails = '',
    bccEmails = '',
    toEmails = '',
    subject,
    templateParams,
    isVoiceMessage = false,
    emailHtmlContent,
    forwardedAttachmentIds,
    sendAsInboxId,
  }) {
    // A group reply names the number it leaves through and goes to its own path, which a server
    // that does not know that path refuses rather than sending it through some other number.
    const path = sendAsInboxId ? 'messages/send_as' : 'messages';
    return axios({
      method: 'post',
      url: `${this.url}/${conversationId}/${path}`,
      data: buildCreatePayload({
        message,
        isPrivate,
        contentAttributes,
        echoId,
        files,
        ccEmails,
        bccEmails,
        toEmails,
        subject,
        templateParams,
        isVoiceMessage,
        emailHtmlContent,
        forwardedAttachmentIds,
        sendAsInboxId,
      }),
    });
  }

  delete(conversationID, messageId, { sentViaInboxId } = {}) {
    const path = sentViaInboxId ? `${messageId}/send_as` : messageId;
    return axios.delete(`${this.url}/${conversationID}/messages/${path}`);
  }

  editContent(conversationID, messageId, content) {
    return axios.patch(
      `${this.url}/${conversationID}/messages/${messageId}/edit_content`,
      { content }
    );
  }

  // A group reply retries and deletes through its own paths, which a server that does not know
  // them refuses rather than acting through some other number.
  retry(conversationID, messageId, { sentViaInboxId } = {}) {
    const action = sentViaInboxId ? 'retry_send_as' : 'retry';
    return axios.post(
      `${this.url}/${conversationID}/messages/${messageId}/${action}`
    );
  }

  // Asks the provider for the file of a history message that arrived without it. The
  // file lands later, as an update of the message.
  fetchMedia(conversationId, messageId) {
    return axios.post(
      `${this.url}/${conversationId}/messages/${messageId}/fetch_media`
    );
  }

  getPreviousMessages({ conversationId, after, before, consolidated }) {
    const params = { before };
    // A WhatsApp group's consolidated timeline (#1131).
    if (consolidated) params.consolidated = true;
    if (after && Number(after) !== Number(before)) {
      params.after = after;
    }
    return axios.get(`${this.url}/${conversationId}/messages`, { params });
  }

  translateMessage(conversationId, messageId, targetLanguage) {
    return axios.post(
      `${this.url}/${conversationId}/messages/${messageId}/translate`,
      {
        target_language: targetLanguage,
      }
    );
  }

  // In a WhatsApp group the reaction goes out through the number the agent sends as.
  toggleReaction(conversationId, messageId, emoji, echoId, sendAsInboxId) {
    return axios.post(
      `${this.url}/${conversationId}/messages/${messageId}/reactions`,
      {
        emoji,
        echo_id: echoId,
        ...(sendAsInboxId ? { send_as_inbox_id: sendAsInboxId } : {}),
      }
    );
  }

  autoTranslate(conversationId, messageIds) {
    return axios.post(`${this.url}/${conversationId}/messages/auto_translate`, {
      message_ids: messageIds,
    });
  }
}

export default new MessageApi();
