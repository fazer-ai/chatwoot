import { getters, mutations, actions } from '../../inboxes';
import types from '../../../mutation-types';
import InboxesAPI from '../../../../api/inboxes';

// The hidden inbox WhatsApp groups are kept in is never shown to anyone (#1091). Every getter of
// the inbox store is read here, list getters and lookups by id alike, and none may hand it out,
// even if the server sent it.
const SYSTEM = {
  id: 99,
  name: 'Grupos do WhatsApp',
  whatsapp_groups_system: true,
  channel_type: 'Channel::Api',
};
const REAL = {
  id: 1,
  name: 'Vendas',
  channel_type: 'Channel::Whatsapp',
  phone_number: '+5511900000001',
};

const mentionsSystem = value =>
  JSON.stringify(value ?? null).includes(SYSTEM.name);

describe('inbox store never hands out the WhatsApp groups system inbox', () => {
  const state = { records: [REAL, SYSTEM], systemInbox: SYSTEM, uiFlags: {} };

  Object.entries(getters).forEach(([name, getter]) => {
    it(`${name} leaves it out`, () => {
      const value = getter(state, getters);
      const result = typeof value === 'function' ? value(SYSTEM.id) : value;
      expect(mentionsSystem(result)).toBe(false);
    });
  });

  it('keeps it out of the records when the server lists it', () => {
    const local = { records: [] };
    mutations[types.SET_INBOXES](local, [REAL, SYSTEM]);
    expect(local.records.map(inbox => inbox.id)).toEqual([REAL.id]);
  });

  it('never asks the server for it', () => {
    expect(actions.getSystemInbox).toBeUndefined();
    expect(InboxesAPI.getSystemInbox).toBeUndefined();
  });
});
