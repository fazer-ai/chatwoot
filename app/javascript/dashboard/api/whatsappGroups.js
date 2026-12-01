/* global axios */
import ApiClient from './ApiClient';

/**
 * Which inbox files each WhatsApp group (Whatsapp::Groups::Admission on the server).
 *
 * A group is hidden in every inbox until one of them is made its owner; then its single
 * conversation lives in the owner, whichever member number delivered each message. A member
 * inbox set to reply can also send in it, from the owner's conversation.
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
    return this.setGroupInboxRole(contactId, inboxId, 'owner');
  }

  // `reply` lets the inbox's number also send in the group from the owner's conversation;
  // `hidden` takes that away. Hiding the owner is hiding the group (`hideGroup`).
  setGroupInboxRole(contactId, inboxId, role) {
    return axios.patch(
      `${this.baseUrl()}/contacts/${contactId}/group_inboxes/${inboxId}`,
      { role }
    );
  }

  hideGroup(contactId) {
    return axios.post(
      `${this.baseUrl()}/contacts/${contactId}/group_inboxes/hide`
    );
  }
}

export default new WhatsappGroupsAPI();
