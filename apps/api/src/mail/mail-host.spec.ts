import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { assertMailHostName, isInternalAddress, isInternalName, resolvePublicMailHost } from './mail-host.js';

const codeOf = async (promise: Promise<unknown>) => promise.then(() => null, (error: { code?: string }) => error.code);
const resolver = (...addresses: string[]) => (async () => addresses.map((address) => ({ address, family: address.includes(':') ? 6 : 4 }))) as never;

describe('servidor de e-mail só na internet', () => {
  const saved = process.env.MAIL_TEST_PLAIN;
  beforeEach(() => {
    delete process.env.MAIL_TEST_PLAIN;
  });
  afterEach(() => {
    if (saved === undefined) delete process.env.MAIL_TEST_PLAIN;
    else process.env.MAIL_TEST_PLAIN = saved;
  });

  it('reconhece os endereços da rede interna', () => {
    for (const address of ['127.0.0.1', '10.1.2.3', '172.16.0.1', '172.31.255.255', '192.168.0.10', '169.254.169.254', '100.64.0.1', '0.0.0.0', '::1', 'fd00::1', 'fe80::1', '::ffff:10.0.0.1']) {
      expect([address, isInternalAddress(address)]).toEqual([address, true]);
    }
    for (const address of ['8.8.8.8', '142.250.0.109', '172.32.0.1', '2607:f8b0:4004:c07::6d']) {
      expect([address, isInternalAddress(address)]).toEqual([address, false]);
    }
  });

  it('recusa nome local ao salvar e aceita o do provedor', () => {
    for (const host of ['localhost', 'postgres', 'api.internal', 'servidor.local', '127.0.0.1', '10.0.0.5']) {
      expect([host, isInternalName(host)]).toEqual([host, true]);
      expect(() => assertMailHostName(host)).toThrow(expect.objectContaining({ code: 'FA627' }));
    }
    expect(isInternalName('smtp.gmail.com')).toBe(false);
    expect(() => assertMailHostName('imap.gmail.com')).not.toThrow();
  });

  it('na conexão, recusa nome que resolve para a rede interna e devolve o endereço conferido', async () => {
    expect(await resolvePublicMailHost('smtp.gmail.com', resolver('142.250.0.109'))).toBe('142.250.0.109');
    expect(await codeOf(resolvePublicMailHost('smtp.exemplo.com.br', resolver('142.250.0.109', '10.0.0.7')))).toBe('FA627');
    expect(await codeOf(resolvePublicMailHost('nao-existe.exemplo', resolver()))).toBe('FA626');
    expect(await codeOf(resolvePublicMailHost('localhost', resolver('127.0.0.1')))).toBe('FA627');
  });

  it('o teste com os servidores falsos locais libera (fora de produção)', async () => {
    process.env.MAIL_TEST_PLAIN = '1';
    expect(() => assertMailHostName('127.0.0.1')).not.toThrow();
    expect(await resolvePublicMailHost('127.0.0.1', resolver())).toBe('127.0.0.1');
  });
});
