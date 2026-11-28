import { pbkdf2Sync } from 'node:crypto';
import { hashPin, isAcceptablePin, PIN_ITERATIONS, pinMatches } from './pin.js';

describe('PIN do PDV', () => {
  it('aceita de 4 a 6 números que não sejam repetidos nem sequência', () => {
    for (const pin of ['1357', '2468', '90210', '135790', '1243']) expect(isAcceptablePin(pin)).toBe(true);
    for (const pin of ['', '123', '1234567', '12a4', ' 1357', '1111', '000000', '1234', '3456', '123456', '9876', '654321', 1357, null]) {
      expect(isAcceptablePin(pin)).toBe(false);
    }
  });

  it('simples aceita de 1 a 6 números quaisquer; forte exige 6 números sem repetir e sem sequência', () => {
    for (const pin of ['1', '0', '11', '1111', '1234', '123456']) expect(isAcceptablePin(pin, 'simple')).toBe(true);
    for (const pin of ['', '1234567', '12a', ' 1', 12]) expect(isAcceptablePin(pin, 'simple')).toBe(false);
    for (const pin of ['285193', '907153']) expect(isAcceptablePin(pin, 'strong')).toBe(true);
    for (const pin of ['28519', '2851933', '285198', '123456', '654321', '111111', '2851a3']) expect(isAcceptablePin(pin, 'strong')).toBe(false);
    expect(isAcceptablePin('1357', 'medium')).toBe(true);
    expect(isAcceptablePin('1', 'medium')).toBe(false);
  });

  it('confere o PIN contra o hash guardado (para não repetir os últimos)', async () => {
    const hash = await hashPin('285193');
    expect(await pinMatches('285193', hash)).toBe(true);
    expect(await pinMatches('285194', hash)).toBe(false);
    expect(await pinMatches('285193', 'md5$1$a$b')).toBe(false);
    expect(await pinMatches('285193', hash.replace(/\$\d+\$/, '$10$'))).toBe(false);
  });

  it('gera o hash no formato que o PDV confere, com sal próprio', async () => {
    const salt = Buffer.alloc(16, 7);
    const hash = await hashPin('1357', salt);
    const [scheme, iterations, saltText, digest] = hash.split('$');
    expect([scheme, Number(iterations)]).toEqual(['pbkdf2-sha256', PIN_ITERATIONS]);
    expect(Buffer.from(saltText, 'base64')).toEqual(salt);
    expect(digest).toBe(pbkdf2Sync('1357', salt, PIN_ITERATIONS, 32, 'sha256').toString('base64'));
    expect(hash).toMatch(/^pbkdf2-sha256\$[0-9]{6,7}\$[A-Za-z0-9+/]{22}==\$[A-Za-z0-9+/]{43}=$/);
    expect(await hashPin('1357')).not.toBe(await hashPin('1357'));
  });
});
