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

  // A numbered page of the inbox's groups: `search` finds them by name among all of them, and
  // `onlyShown` keeps those on here. `meta` has the totals of the search, `total` and `shown_total`.
  inboxGroups(inboxId, { page = 1, search = '', onlyShown = false } = {}) {
    const params = { page };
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

  // Turns on (`shown`) or off, in the background, the groups checked by hand (`contactIds`) or,
  // without them, every group of `search` (and only those on here with `onlyShown`), read on the
  // server when the action starts. Answers with the operation, or, with `dryRun`, with the count
  // of groups it would change.
  bulkSetShown(
    inboxId,
    { shown, contactIds = null, search = '', onlyShown = false, dryRun = false }
  ) {
    const body = { shown };
    if (contactIds) body.contact_ids = contactIds;
    else {
      body.all = true;
      if (search) body.q = search;
      if (onlyShown) body.filter = 'shown';
    }
    if (dryRun) body.dry_run = true;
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
