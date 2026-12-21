import { describe, expect, it } from 'vitest';
import { outOfOrder } from '../scripts/migration-order.mjs';

const main = ['0297_a.sql', '0299_b.sql', '0300_c.sql'];

describe('ordem das migrations', () => {
  it('aceita a que vem depois da última, várias de uma vez e nenhuma', () => {
    expect(outOfOrder([main, [...main, '0301_d.sql', '0302_e.sql']])).toEqual([]);
    expect(outOfOrder([main, main])).toEqual([]);
  });

  it('recusa a que preenche um número pulado e a que repete o número da última', () => {
    expect(outOfOrder([main, [...main, '0298_d.sql']])).toEqual([{ name: '0298_d.sql', last: '0300_c.sql' }]);
    expect(outOfOrder([main, [...main, '0300_d.sql']])).toEqual([{ name: '0300_d.sql', last: '0300_c.sql' }]);
  });

  it('branch atrasada: compara com a main de agora, mesmo sem ter as migrations novas dela', () => {
    expect(outOfOrder([main, ['0297_a.sql', '0298_d.sql']])).toEqual([{ name: '0298_d.sql', last: '0300_c.sql' }]);
  });

  it('a que já entrou errada na main continua barrando até ser renumerada', () => {
    const broken = [...main, '0298_d.sql'];
    expect(outOfOrder([main, broken, [...broken, '0301_e.sql']])).toEqual([{ name: '0298_d.sql', last: '0300_c.sql' }]);
    expect(outOfOrder([main, broken, [...main, '0301_d.sql']])).toEqual([]);
  });
});
