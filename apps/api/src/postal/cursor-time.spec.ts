import { isCursorTime } from './postal-code.controller.js';

describe('horário do cursor dos CEPs da cidade', () => {
  it('aceita o texto do PostgreSQL (fuso de duas casas, que travava o caixa) e o ISO', () => {
    for (const ok of [
      '2026-11-30 02:24:47.849322+00',
      '2026-11-30 02:24:47+00',
      '2026-11-30 02:24:47.8-03',
      '2026-11-30 02:24:47.849322+05:30',
      '2026-11-30T02:24:47.849Z',
      '2026-11-30T02:24:47',
    ]) {
      expect(isCursorTime(ok), ok).toBe(true);
    }
  });

  it('recusa o que não é horário', () => {
    for (const bad of ['', 'ontem', '2026-13-40 02:24:47+00', '2026-11-30', '2026-11-30 02:24:47.1234567+00', "2026-11-30 02:24:47+00' OR 1=1", '2026-11-30 25:00:00+00']) {
      expect(isCursorTime(bad), bad).toBe(false);
    }
  });
});
