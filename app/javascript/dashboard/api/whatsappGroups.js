/* global axios */
import ApiClient from './ApiClient';

/**
 * Which inbox shows each WhatsApp group (Whatsapp::Groups::Admission on the server).
 *
 * A group is hidden in every inbox until it is shown in one of them; then its single
 * conversation lives there, whichever member number delivered each message.
 */
class WhatsappGroupsAPI extends ApiClient {
  constructor() {
    super('', { accountScoped: true });
  }

  inboxGroups(inboxId, page = 1) {
    return axios.get(`${this.baseUrl()}/inboxes/${inboxId}/whatsapp_groups`, {
      params: { page },
    });
  }

  // `true` shows the group in this inbox, bringing it from another inbox that shows it.
  // `false` hides it, only while this inbox is the one showing it.
  setGroupShown(inboxId, contactId, shown) {
    return axios.patch(
      `${this.baseUrl()}/inboxes/${inboxId}/whatsapp_groups/${contactId}`,
      { shown }
    );
  }

  groupInboxes(contactId) {
    return axios.get(`${this.baseUrl()}/contacts/${contactId}/group_inboxes`);
  }

  makeOwner(contactId, inboxId) {
    return axios.patch(
      `${this.baseUrl()}/contacts/${contactId}/group_inboxes/${inboxId}`
    );
  }

  hideGroup(contactId) {
    return axios.post(
      `${this.baseUrl()}/contacts/${contactId}/group_inboxes/hide`
    );
  }
}

export default new WhatsappGroupsAPI();
