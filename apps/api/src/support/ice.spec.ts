import { createHmac } from 'node:crypto';
import { describe, expect, it } from 'vitest';
import { iceServers } from './ice.js';

describe('servidores de apoio da chamada', () => {
  it('sem configuração, só o STUN público; "off" desliga', () => {
    expect(iceServers({}, 1000)).toEqual([{ urls: ['stun:stun.l.google.com:19302'] }]);
    expect(iceServers({ STUN_URLS: 'off' }, 1000)).toEqual([]);
    expect(iceServers({ STUN_URLS: 'stun:turn.exemplo.com:3478, lixo, http://x' }, 1000)).toEqual([{ urls: ['stun:turn.exemplo.com:3478'] }]);
  });

  it('com o servidor de apoio, entrega senha temporária derivada do segredo, nunca o segredo', () => {
    const servers = iceServers({ STUN_URLS: 'off', TURN_URLS: 'turn:turn.exemplo.com:3478,turn:turn.exemplo.com:3478?transport=tcp', TURN_SECRET: 'segredo-do-coturn' }, 1000);
    expect(servers).toEqual([{
      urls: ['turn:turn.exemplo.com:3478', 'turn:turn.exemplo.com:3478?transport=tcp'],
      username: '22600:suri',
      credential: createHmac('sha1', 'segredo-do-coturn').update('22600:suri').digest('base64'),
    }]);
    expect(JSON.stringify(servers)).not.toContain('segredo-do-coturn');
  });

  it('endereço sem segredo (ou segredo sem endereço) não entra', () => {
    expect(iceServers({ STUN_URLS: 'off', TURN_URLS: 'turn:turn.exemplo.com:3478' }, 1000)).toEqual([]);
    expect(iceServers({ STUN_URLS: 'off', TURN_SECRET: 'x' }, 1000)).toEqual([]);
  });
});
