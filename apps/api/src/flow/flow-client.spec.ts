import { FLOW_KEY, FlowClient, flowUrl } from './flow-client.js';

const BASE = 'https://flow.test/api';
const KEY = 'flw_chave_de_teste_1234';

type Call = { url: string; init: RequestInit };
function fakeFlow(answer: (call: Call) => Response | Promise<Response>) {
  const calls: Call[] = [];
  const fetcher = async (url: string, init: RequestInit) => {
    calls.push({ url, init });
    return answer({ url, init });
  };
  return { calls, fetcher };
}
const json = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

describe('configuração do Flow', () => {
  it('precisa do endereço; aceita caminho; tira a barra do fim; recusa o que não é endereço', () => {
    expect(flowUrl({ FLOW_URL: 'https://flow.test/api/' })).toBe(BASE);
    expect(flowUrl({ FLOW_URL: 'https://flow.test' })).toBe('https://flow.test');
    expect(flowUrl({})).toBeNull();
    expect(flowUrl({ FLOW_URL: 'flow.test' })).toBeNull();
    expect(flowUrl({ FLOW_URL: 'https://flow.test/api?x=1' })).toBeNull();
    expect(flowUrl({ FLOW_URL: 'ftp://flow.test' })).toBeNull();
  });

  it('a chave começa com flw_ e tem de 16 a 200 caracteres depois', () => {
    expect(FLOW_KEY.test(KEY)).toBe(true);
    expect(FLOW_KEY.test('flw_curta')).toBe(false);
    expect(FLOW_KEY.test('cat_chave_de_teste_1234')).toBe(false);
    expect(FLOW_KEY.test('flw_chave de teste 1234')).toBe(false);
    expect(FLOW_KEY.test(`flw_${'a'.repeat(201)}`)).toBe(false);
  });
});

describe('chamadas ao Flow', () => {
  it('cria a entrega com a chave no cabeçalho, sem seguir redirecionamento, e devolve o número do Flow', async () => {
    const flow = fakeFlow(() => json(201, { id: 'ENT-1', status: 'accepted' }));
    const result = await new FlowClient(BASE, KEY, flow.fetcher).createDelivery({ id: 'x' });
    expect(result).toEqual({ outcome: 'ok', externalId: 'ENT-1' });
    expect(flow.calls[0].url).toBe(`${BASE}/erp/v1/deliveries`);
    expect(flow.calls[0].init).toMatchObject({ method: 'POST', redirect: 'manual', body: '{"id":"x"}' });
    expect((flow.calls[0].init.headers as Record<string, string>).Authorization).toBe(`Bearer ${KEY}`);
    expect(flow.calls[0].url).not.toContain(KEY);
    expect(flow.calls[0].init.signal).toBeInstanceOf(AbortSignal);
    // Número numérico também vale.
    expect(await new FlowClient(BASE, KEY, fakeFlow(() => json(200, { id: 42 })).fetcher).createDelivery({})).toEqual({ outcome: 'ok', externalId: '42' });
  });

  it('resposta sem número válido tenta de novo', async () => {
    for (const body of [{}, { id: '' }, { id: 'x'.repeat(101) }, { id: 'A\nB' }, null]) {
      expect(await new FlowClient(BASE, KEY, fakeFlow(() => json(201, body)).fetcher).createDelivery({})).toEqual({ outcome: 'retry', error: 'invalid_response' });
    }
    const notJson = fakeFlow(() => new Response('<html>', { status: 200 }));
    expect(await new FlowClient(BASE, KEY, notJson.fetcher).createDelivery({})).toEqual({ outcome: 'retry', error: 'invalid_response' });
  });

  it('classifica as respostas de erro e guarda só o status e o código curto', async () => {
    const cases: [number, unknown, string, string][] = [
      [401, { code: 'BAD_KEY' }, 'unauthorized', 'HTTP 401 BAD_KEY'],
      [403, {}, 'unauthorized', 'HTTP 403'],
      [408, {}, 'retry', 'HTTP 408'],
      [429, { code: 'SLOW_DOWN' }, 'retry', 'HTTP 429 SLOW_DOWN'],
      [500, { message: 'Rua das Flores, 10' }, 'retry', 'HTTP 500'],
      [503, {}, 'retry', 'HTTP 503'],
      [422, { code: 'INVALID_ADDRESS', detail: 'Rua das Flores' }, 'rejected', 'HTTP 422 INVALID_ADDRESS'],
      [404, { code: 'código com espaço' }, 'rejected', 'HTTP 404'],
      [409, { code: 'X'.repeat(41) }, 'rejected', 'HTTP 409'],
      [302, null, 'rejected', 'HTTP 302'],
    ];
    for (const [status, body, outcome, error] of cases) {
      const flow = fakeFlow(() => (body === null ? new Response(null, { status, headers: { Location: 'https://outro.test' } }) : json(status, body)));
      expect(await new FlowClient(BASE, KEY, flow.fetcher).createDelivery({})).toEqual({ outcome, error });
    }
  });

  it('sem resposta: tempo esgotado ou rede, tenta de novo', async () => {
    const timeout = fakeFlow(() => { throw Object.assign(new Error('demorou'), { name: 'TimeoutError' }); });
    expect(await new FlowClient(BASE, KEY, timeout.fetcher).createDelivery({})).toEqual({ outcome: 'retry', error: 'timeout' });
    const down = fakeFlow(() => { throw new TypeError('fetch failed'); });
    expect(await new FlowClient(BASE, KEY, down.fetcher).cancelDelivery('ENT-1', {})).toEqual({ outcome: 'retry', error: 'network' });
  });

  it('cancela pelo número do Flow (codificado na URL); entrega já feita é recusa', async () => {
    const flow = fakeFlow(() => json(200, { status: 'cancelled' }));
    expect(await new FlowClient(BASE, KEY, flow.fetcher).cancelDelivery('ENT/9', { reason: 'sale_cancelled' })).toEqual({ outcome: 'ok' });
    expect(flow.calls[0].url).toBe(`${BASE}/erp/v1/deliveries/ENT%2F9/cancel`);
    expect(flow.calls[0].init.body).toBe('{"reason":"sale_cancelled"}');
    const delivered = fakeFlow(() => json(409, { code: 'ALREADY_DELIVERED' }));
    expect(await new FlowClient(BASE, KEY, delivered.fetcher).cancelDelivery('ENT-9', {})).toEqual({ outcome: 'rejected', error: 'HTTP 409 ALREADY_DELIVERED' });
  });

  it('avisa o andamento pelo número do Flow; erro passageiro tenta de novo', async () => {
    const flow = fakeFlow(() => json(200, {}));
    const body = { status: 'accepted' as const, at: '2026-11-30T12:00:00.000Z' };
    expect(await new FlowClient(BASE, KEY, flow.fetcher).updateStatus('ENT/9', body)).toEqual({ outcome: 'ok' });
    expect(flow.calls[0].url).toBe(`${BASE}/erp/v1/deliveries/ENT%2F9/status`);
    expect(flow.calls[0].init).toMatchObject({ method: 'POST', body: JSON.stringify(body) });
    const down = fakeFlow(() => json(502, {}));
    expect(await new FlowClient(BASE, KEY, down.fetcher).updateStatus('ENT-9', body)).toEqual({ outcome: 'retry', error: 'HTTP 502' });
    // Flow sem a rota ainda: tenta de novo; outra recusa encerra.
    const old = fakeFlow(() => json(404, {}));
    expect(await new FlowClient(BASE, KEY, old.fetcher).updateStatus('ENT-9', body)).toEqual({ outcome: 'retry', error: 'HTTP 404' });
    const refused = fakeFlow(() => json(422, { code: 'BAD_STATUS' }));
    expect(await new FlowClient(BASE, KEY, refused.fetcher).updateStatus('ENT-9', body)).toEqual({ outcome: 'rejected', error: 'HTTP 422 BAD_STATUS' });
  });

  it('avisos do pedido (v3): andamento em /status, alteração em /changes; sem a rota tenta de novo', async () => {
    const flow = fakeFlow(() => json(200, {}));
    const client = new FlowClient(BASE, KEY, flow.fetcher);
    expect(await client.orderNotice('PED/1', 'separating', { status: 'separating' })).toEqual({ outcome: 'ok' });
    expect(await client.orderNotice('PED-1', 'change', { change_id: 'c' })).toEqual({ outcome: 'ok' });
    expect(flow.calls.map((c) => [c.url, c.init.method, c.init.body])).toEqual([
      [`${BASE}/erp/v1/orders/PED%2F1/status`, 'POST', JSON.stringify({ status: 'separating' })],
      [`${BASE}/erp/v1/orders/PED-1/changes`, 'POST', JSON.stringify({ change_id: 'c' })],
    ]);
    const old = fakeFlow(() => json(405, {}));
    expect(await new FlowClient(BASE, KEY, old.fetcher).orderNotice('PED-1', 'ready', {})).toEqual({ outcome: 'retry', error: 'HTTP 405' });
    const refused = fakeFlow(() => json(422, { code: 'ORDER_CLOSED' }));
    expect(await new FlowClient(BASE, KEY, refused.fetcher).orderNotice('PED-1', 'cancelled', {})).toEqual({ outcome: 'rejected', error: 'HTTP 422 ORDER_CLOSED' });
    const key = fakeFlow(() => json(401, {}));
    expect(await new FlowClient(BASE, KEY, key.fetcher).orderNotice('PED-1', 'ready', {})).toEqual({ outcome: 'unauthorized', error: 'HTTP 401' });
  });

  it('corrige o endereço com o CNPJ da filial; cada resposta do Flow vira um resultado', async () => {
    const flow = fakeFlow(() => json(200, { id: 'FE-11' }));
    expect(await new FlowClient(BASE, KEY, flow.fetcher).correctAddress('FE/11', '11222333000181', 'Rua A, 10, Curitiba, PR')).toBe('ok');
    expect(flow.calls[0].url).toBe(`${BASE}/erp/v1/deliveries/FE%2F11/address`);
    expect(flow.calls[0].init).toMatchObject({ method: 'POST', body: JSON.stringify({ address: 'Rua A, 10, Curitiba, PR' }) });
    expect(flow.calls[0].init.headers).toMatchObject({ Authorization: `Bearer ${KEY}`, 'X-Store-Cnpj': '11222333000181' });
    const answer = async (status: number, body: unknown) =>
      new FlowClient(BASE, KEY, fakeFlow(() => json(status, body)).fetcher).correctAddress('FE-11', '11222333000181', 'Rua A, 10');
    expect(await answer(409, { code: 'ALREADY_ASSIGNED' })).toBe('already_assigned');
    expect(await answer(409, { code: 'CANCELLED' })).toBe('cancelled');
    expect(await answer(404, { code: 'NOT_FOUND' })).toBe('not_found');
    expect(await answer(422, { code: 'INVALID_ADDRESS' })).toBe('invalid');
    expect(await answer(401, {})).toBe('unauthorized');
    expect(await answer(503, {})).toBe('unavailable');
    const down = fakeFlow(() => { throw new TypeError('fetch failed'); });
    expect(await new FlowClient(BASE, KEY, down.fetcher).correctAddress('FE-11', '1', 'Rua A, 10')).toBe('unavailable');
  });

  it('confere a chave no ping', async () => {
    const verdict = (status: number) => new FlowClient(BASE, KEY, fakeFlow(() => json(status, { store: 'Loja' })).fetcher).verify();
    expect(await verdict(200)).toBe('ok');
    expect(await verdict(401)).toBe('refused');
    expect(await verdict(403)).toBe('refused');
    expect(await verdict(500)).toBe('unavailable');
    expect(await verdict(404)).toBe('unavailable');
    const down = fakeFlow(() => { throw new TypeError('fetch failed'); });
    expect(await new FlowClient(BASE, KEY, down.fetcher).verify()).toBe('unavailable');
    const ping = fakeFlow(() => json(200, {}));
    await new FlowClient(BASE, KEY, ping.fetcher).verify();
    expect(ping.calls[0]).toMatchObject({ url: `${BASE}/erp/v1/ping`, init: { method: 'GET' } });
  });
});

describe('pedidos do Flow', () => {
  it('busca os pendentes com a chave; até 100 por vez; corpo fora do formato tenta de novo', async () => {
    const many = Array.from({ length: 120 }, (_, i) => ({ id: `PED-${i}` }));
    const flow = fakeFlow(() => json(200, { orders: many }));
    const result = await new FlowClient(BASE, KEY, flow.fetcher).listOrders();
    expect(result.outcome).toBe('ok');
    expect(result.orders).toHaveLength(100);
    expect(flow.calls[0]).toMatchObject({ url: `${BASE}/erp/v1/orders?status=pending`, init: { method: 'GET', redirect: 'manual' } });
    expect((flow.calls[0].init.headers as Record<string, string>).Authorization).toBe(`Bearer ${KEY}`);
    expect(await new FlowClient(BASE, KEY, fakeFlow(() => json(200, { pedidos: [] })).fetcher).listOrders()).toEqual({ outcome: 'retry', error: 'invalid_response' });
    expect(await new FlowClient(BASE, KEY, fakeFlow(() => json(401, { code: 'BAD_KEY' })).fetcher).listOrders()).toEqual({ outcome: 'unauthorized', error: 'HTTP 401 BAD_KEY' });
    expect(await new FlowClient(BASE, KEY, fakeFlow(() => Promise.reject(new TypeError('fetch failed'))).fetcher).listOrders()).toEqual({ outcome: 'retry', error: 'network' });
  });

  it('confirma o pedido com o código do orçamento; o número vai escapado no caminho', async () => {
    const flow = fakeFlow(() => json(200, {}));
    expect(await new FlowClient(BASE, KEY, flow.fetcher).ackOrder('PED/1', { quote_code: 'F000001', result: 'created' })).toEqual({ outcome: 'ok' });
    expect(flow.calls[0]).toMatchObject({ url: `${BASE}/erp/v1/orders/PED%2F1/ack`, init: { method: 'POST', body: '{"quote_code":"F000001","result":"created"}' } });
    expect(await new FlowClient(BASE, KEY, fakeFlow(() => json(503, {})).fetcher).ackOrder('PED-1', { quote_code: null, result: 'rejected' })).toEqual({ outcome: 'retry', error: 'HTTP 503' });
  });
});
