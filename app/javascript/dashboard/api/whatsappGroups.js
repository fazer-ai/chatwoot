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
  // name, `filter` keeps those on here (`shown`) or those off (`hidden`).
  inboxGroups(inboxId, { offset = 0, search = '', filter = 'all' } = {}) {
    const params = { offset };
    if (search) params.q = search;
    if (filter === 'shown') params.shown = true;
    if (filter === 'hidden') params.shown = false;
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

  // Turns on (`shown`) or off every group listed under `search` and `filter`, in the background,
  // and answers with the operation. With `dryRun`, only answers the groups it would change, whose
  // `contactIds` the action is then limited to.
  bulkSetShown(
    inboxId,
    { shown, search = '', filter = 'all', dryRun = false, contactIds = null }
  ) {
    const body = { shown };
    if (search) body.q = search;
    if (filter !== 'all') body.filter = filter;
    if (dryRun) body.dry_run = true;
    if (contactIds) body.contact_ids = contactIds;
    return axios.post(
      `${this.baseUrl()}/inboxes/${inboxId}/whatsapp_groups/bulk`,
      body
    );
  }

  // The inbox's current bulk operation, running or finished, or null.
  bulkStatus(inboxId) {
    return axios.get(
      `${this.baseUrl()}/inboxes/${inboxId}/whatsapp_groups/bulk`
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
