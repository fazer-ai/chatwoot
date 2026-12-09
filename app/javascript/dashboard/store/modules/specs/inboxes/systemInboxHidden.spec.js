import { getters, actions } from '../../inboxes';
import InboxesAPI from '../../../../api/inboxes';

// The hidden inbox WhatsApp groups are kept in is never shown to anyone (#1091). The server never
// lists it (whatsapp_groups_system_inbox_hidden_spec.rb), and the store keeps no side channel for
// it: every getter, list getters and lookups by id alike, is read here with the state the store
// used to hold it in, and none may hand it out.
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

// By name, or by id wherever an inbox or a list of inbox ids comes out.
const idsIn = value => {
  if (Array.isArray(value)) return value.flatMap(idsIn);
  if (value && typeof value === 'object') return [value.id];
  return [value];
};
const mentionsSystem = value =>
  JSON.stringify(value ?? null).includes(SYSTEM.name) ||
  idsIn(value).includes(SYSTEM.id);

describe('inbox store never hands out the WhatsApp groups system inbox', () => {
  const state = { records: [REAL], systemInbox: SYSTEM, uiFlags: {} };

  Object.entries(getters).forEach(([name, getter]) => {
    it(`${name} leaves it out`, () => {
      const value = getter(state, getters);
      const result = typeof value === 'function' ? value(SYSTEM.id) : value;
      expect(mentionsSystem(result)).toBe(false);
    });
  });

  // /inbox/<id> and the inbox settings page resolve the inbox through these lookups, so the
  // system inbox's URL behaves as an inbox that does not exist.
  it('looks the system inbox up exactly as an inbox that does not exist', () => {
    expect(getters.getInbox(state)(SYSTEM.id)).toEqual(
      getters.getInbox(state)(12345)
    );
    expect(getters.getInboxById(state)(SYSTEM.id)).toEqual(
      getters.getInboxById(state)(12345)
    );
  });

  it('never asks the server for it', () => {
    expect(actions.getSystemInbox).toBeUndefined();
    expect(InboxesAPI.getSystemInbox).toBeUndefined();
  });
});
