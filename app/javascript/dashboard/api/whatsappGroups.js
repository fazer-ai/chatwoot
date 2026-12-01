/* global axios */
import ApiClient from './ApiClient';

/**
 * Which inbox files each WhatsApp group (Whatsapp::Groups::Admission on the server).
 *
 * A group is hidden in every inbox until one of them is made its owner; then its single
 * conversation lives in the owner, whichever member number delivered each message.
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

  // `reply_off` takes the reply role away and nothing else, so a row that became the owner
  // meanwhile is not hidden; `hidden` on the owner hides the group.
  setInboxGroupRole(inboxId, contactId, role) {
    return axios.patch(
      `${this.baseUrl()}/inboxes/${inboxId}/whatsapp_groups/${contactId}`,
      { role }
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
