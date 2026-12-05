/* global axios */
import ApiClient from './ApiClient';

/**
 * Which inboxes each WhatsApp group is on in (Whatsapp::Groups::Enable and Disable on the
 * server). Each inbox turns a group on or off on its own, and the group's one conversation is
 * seen through every inbox it is on in.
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

  // Turns the group on (`true`) or off (`false`) in this inbox only.
  setGroupShown(inboxId, contactId, shown) {
    return axios.patch(
      `${this.baseUrl()}/inboxes/${inboxId}/whatsapp_groups/${contactId}`,
      { shown }
    );
  }

  // Turns the group off in every inbox it is on in.
  disableEverywhere(inboxId, contactId) {
    return axios.post(
      `${this.baseUrl()}/inboxes/${inboxId}/whatsapp_groups/${contactId}/disable_everywhere`
    );
  }

  groupInboxes(contactId) {
    return axios.get(`${this.baseUrl()}/contacts/${contactId}/group_inboxes`);
  }
}

export default new WhatsappGroupsAPI();
