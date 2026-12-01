import { parseUpdatedSince } from './flow-order.service.js';

// Filtro updated_since da lista de produtos do Flow (contrato, seção 6).
describe('parseUpdatedSince', () => {
  it('sem o parâmetro, sem filtro', () => {
    expect(parseUpdatedSince(undefined)).toBeNull();
  });

  it('aceita ISO 8601 com fuso, com ou sem segundos e fração', () => {
    for (const value of [
      '2026-12-01T03:00:00.000Z',
      '2026-12-01T03:00Z',
      '2026-12-01T03:00:00Z',
      '2026-12-01T00:00:00-03:00',
      '2026-12-01T00:00:00.123456+05:30',
      '2028-02-29T12:00:00Z',
      '2026-12-01T00:00:00+14:00',
      '2026-12-01T00:00:00-12:00',
      '0001-01-01T00:00:00Z',
      '9999-12-31T23:59:59.999999Z',
    ]) {
      expect(parseUpdatedSince(value)).toBe(value);
    }
  });

  it('recusa formato, data ou hora que não existem e o parâmetro repetido', () => {
    for (const value of [
      '',
      '2026-12-01',
      '2026-12-01T03:00:00',
      '2026-12-01 03:00:00Z',
      '01/12/2026',
      '2026-13-01T00:00:00Z',
      '2026-00-10T00:00:00Z',
      '2026-02-29T00:00:00Z',
      '2026-04-31T00:00:00Z',
      '2026-12-00T00:00:00Z',
      '2026-12-01T24:00:00Z',
      '2026-12-01T23:60:00Z',
      '2026-12-01T23:00:60Z',
      '2026-12-01T00:00:00+24:00',
      '2026-12-01T00:00:00+16:00',
      '2026-12-01T00:00:00-23:59',
      '2026-12-01T00:00:00+14:01',
      '2026-12-01T00:00:00-14:30',
      '2026-12-01T00:00:00+05:60',
      '2026-12-01T00:00:00.1234567Z',
      '0000-01-01T00:00:00Z',
      'infinity',
      ' 2026-12-01T03:00:00Z',
      ['2026-12-01T03:00:00Z', '2026-12-02T03:00:00Z'],
      12345,
      null,
    ]) {
      expect(parseUpdatedSince(value)).toBeUndefined();
    }
  });
});
