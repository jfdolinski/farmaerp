import { orderNoticeBody } from './flow-delivery.service.js';

describe('corpo do aviso do pedido (contrato v3)', () => {
  const at = new Date('2026-12-01T21:00:00.000Z');

  it('andamento vai com status, o código do orçamento e a hora; cancelado leva o motivo', () => {
    expect(orderNoticeBody('separating', { quote_code: 'F000012' }, at)).toEqual({ status: 'separating', quote_code: 'F000012', at: '2026-12-01T21:00:00.000Z' });
    expect(orderNoticeBody('cancelled', { quote_code: 'F000012', reason: 'Produto em falta' }, at))
      .toEqual({ status: 'cancelled', quote_code: 'F000012', reason: 'Produto em falta', at: '2026-12-01T21:00:00.000Z' });
  });

  it('alteração vai com o número dela, os itens e os totais, sem status', () => {
    const payload = { quote_code: 'F000012', change_id: 'c1', original: [], proposed: [], total_before: 10, total_after: 8 };
    expect(orderNoticeBody('change', payload, at)).toEqual({ ...payload, at: '2026-12-01T21:00:00.000Z' });
  });
});
