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

  // A page of the inbox's groups from `offset` (the rows already listed): `search` finds them by
  // name, `onlyShown` keeps those on here.
  inboxGroups(inboxId, { offset = 0, search = '', onlyShown = false } = {}) {
    const params = { offset };
    if (search) params.q = search;
    if (onlyShown) params.shown = true;
    return axios.get(`${this.baseUrl()}/inboxes/${inboxId}/whatsapp_groups`, {
      params,
    });
  }

  // One group as the list shows it.
  inboxGroup(inboxId, contactId) {
    return axios.get(
      `${this.baseUrl()}/inboxes/${inboxId}/whatsapp_groups/${contactId}`
    );
  }

  // Turns the group on (`true`) or off (`false`) in this inbox only, and answers with its row.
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
