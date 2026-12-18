// Entregas do balcão para o Flow contra o banco real e um Flow falso (HTTP local): chave por filial
// (conferida e cifrada), envio pela rotina, número do Flow na venda, nova tentativa, recusa e
// cancelamento. Nada sai para o Flow de verdade.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { createHmac, generateKeyPairSync, randomBytes, randomInt, sign } from 'node:crypto';
import { createServer, IncomingMessage, Server } from 'node:http';
import { AddressInfo } from 'node:net';
import { Writable } from 'node:stream';
import pg from 'pg';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { FlowDeliveryService } from './../src/flow/flow-delivery.service.js';
import { FlowOrderService } from './../src/flow/flow-order.service.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';
import { challengeMessage, pairingProofMessage } from './../src/terminals/terminal-crypto.js';

const ADMIN_EMAIL = 'admin@farmaerp.test';
const OPERATOR_EMAIL = 'operador@farmaerp.test';
const DEV_PASSWORD = 'farmaerp-dev-123';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const DIPIRONA = '019a0000-0000-7000-8000-000000000027';
const OPERATOR_ID = '019a0000-0000-7000-8000-000000000009';
const ADMIN_ID = '019a0000-0000-7000-8000-000000000008';
const KEY = 'flw_chave_da_loja_centro_01';
const REFUSED_KEY = 'flw_chave_que_o_flow_recusa';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

let clockMs = Date.now();
function uuidV7() {
  clockMs += 1;
  const bytes = randomBytes(16);
  bytes.writeUIntBE(clockMs, 0, 6);
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = bytes.toString('hex');
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

/** Comando direto no banco pela conexão do migrador (para montar o que só o tempo faria). */
async function asMigrator<T>(sql: string, params: unknown[]): Promise<T[]> {
  const client = new pg.Client({
    host: process.env.DB_HOST ?? '127.0.0.1',
    port: Number(process.env.DB_PORT ?? 5432),
    user: 'farmaerp_migrator',
    password: process.env.FARMAERP_MIGRATOR_PASSWORD,
    database: process.env.DB_NAME,
  });
  await client.connect();
  try {
    return (await client.query(sql, params)).rows as T[];
  } finally {
    await client.end();
  }
}

describe('entregas para o Flow contra o banco real', () => {
  let app: INestApplication<App>;
  let flow: Server;
  let base: string;
  let service: FlowDeliveryService;
  let orders: FlowOrderService;
  let token: string;
  let sessionId: string;
  const sessions = new Map<string, string>();
  // Tudo o que a API escreve no log (para conferir que dado pessoal não vai para lá).
  const logs: string[] = [];
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const server = () => app.getHttpServer();
  const admin = (method: 'get' | 'post' | 'put' | 'delete', path: string, email = ADMIN_EMAIL) =>
    request(server())[method](`/admin${path}`).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  let sequence = 0;
  const push = (items: Json[]) =>
    request(server()).post('/terminals/sync/push').set('X-Forwarded-For', ip).set('Authorization', `Bearer ${token}`)
      .send({ items: items.map((item) => { sequence += 1; return { id: uuidV7(), sequence, ...item }; }) });
  const number = Math.floor(Date.now() / 1000) % 800000 + 1000;
  let offset = 0;

  // O Flow falso: o que recebeu e o que responde.
  const received: { method: string; path: string; auth: string | undefined; body: Json | null; cnpj?: string }[] = [];
  // Pedidos pendentes que o Flow falso devolve e a resposta à confirmação.
  let pending: Json[] = [];
  let ackReply: (path: string) => { status: number; body: unknown } = () => ({ status: 200, body: { ok: true } });
  let reply: (path: string) => { status: number; body: unknown } = () => ({ status: 201, body: { id: `ENT-${randomInt(1e6)}` } });

  async function soldWithDelivery() {
    const saleId = uuidV7();
    const sale = {
      id: saleId, number: number + offset++, cash_session_id: sessionId, operator_id: OPERATOR_ID, customer_id: null, sold_at: new Date().toISOString(), fiscal_model: '65',
      items: [{ id: uuidV7(), line: 1, product_id: DIPIRONA, quantity: 2, unit_price: 12.9, discount: 0, total: 25.8 }],
      payments: [{ id: uuidV7(), method: 'cash', amount: 25.8, change: 0 }], subtotal: 25.8, discount_total: 0, total: 25.8,
    };
    const delivery = { sale_id: saleId, address: 'Rua Exemplo, 100 - Centro', contact_name: 'Cliente Teste', phone: '41999990000', note: 'Tocar a campainha' };
    const results = (await push([{ kind: 'sale', payload: sale }, { kind: 'sale_delivery', payload: delivery }]).expect(200)).body.results as Json[];
    expect(results.map((r) => r.status)).toEqual(['applied', 'applied']);
    const [row] = await asMigrator<{ id: string }>('SELECT id FROM sale_delivery WHERE sale_id = $1', [saleId]);
    return { saleId, deliveryId: row.id };
  }
  const detail = async (saleId: string) => ((await admin('get', `/sales/${saleId}`).expect(200)).body as Json).delivery as Json;

  beforeAll(async () => {
    flow = createServer((req: IncomingMessage, res) => {
      const chunks: Buffer[] = [];
      req.on('data', (chunk: Buffer) => chunks.push(chunk));
      req.on('end', () => {
        const raw = Buffer.concat(chunks).toString('utf8');
        const path = req.url ?? '';
        received.push({
          method: req.method ?? '', path, auth: req.headers.authorization, body: raw ? (JSON.parse(raw) as Json) : null,
          ...(typeof req.headers['x-store-cnpj'] === 'string' ? { cnpj: req.headers['x-store-cnpj'] } : {}),
        });
        const answer = req.headers.authorization === `Bearer ${REFUSED_KEY}`
          ? { status: 401, body: { code: 'BAD_KEY' } }
          : path === '/api/erp/v1/ping' ? { status: 200, body: { store: 'Loja Centro' } }
          : path === '/api/erp/v1/orders?status=pending' ? { status: 200, body: { orders: pending } }
          : path.endsWith('/ack') ? ackReply(path) : reply(path);
        res.writeHead(answer.status, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify(answer.body));
      });
    });
    await new Promise<void>((resolve) => flow.listen(0, '127.0.0.1', resolve));
    base = `http://127.0.0.1:${(flow.address() as AddressInfo).port}/api`;

    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger).useValue(new AppLogger(createPinoLogger(new Writable({ write: (chunk: Buffer, _e, cb) => { logs.push(chunk.toString('utf8')); cb(); } })))).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication({ rawBody: true });
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    service = app.get(FlowDeliveryService);
    orders = app.get(FlowOrderService);
    orders.useFlow(base);
    for (const email of [ADMIN_EMAIL, OPERATOR_EMAIL]) {
      sessions.set(email, ((await request(server()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: DEV_PASSWORD }).expect(200)).body as Json).token as string);
    }
    const { publicKey, privateKey } = generateKeyPairSync('ed25519');
    const key = publicKey.export({ format: 'jwk' }).x!;
    const signText = (message: string) => sign(null, Buffer.from(message), privateKey).toString('base64url');
    const pairing = (await request(server()).post('/terminals/pairing/requests').set('X-Forwarded-For', ip).send({
      publicKey: key, signature: signText(pairingProofMessage(key)), platform: 'windows', deviceName: 'CAIXA-FLOW', appVersion: '0.2.52', keyStorage: 'system',
    }).expect(201)).body as Json;
    const terminalId = ((await request(server()).post(`/admin/pairing/${pairing.code}/claim`).set('X-Forwarded-For', ip)
      .set('Authorization', `Bearer ${sessions.get(ADMIN_EMAIL)}`).send({ branchId: CENTRO }).expect(201)).body as Json).terminalId as string;
    await request(server()).post(`/admin/terminals/${terminalId}/approve`).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(ADMIN_EMAIL)}`)
      .send({ name: `Caixa Flow ${Date.now()}`, profile: 'cashier' }).expect(200);
    const challenge = ((await request(server()).post('/terminals/auth/challenge').set('X-Forwarded-For', ip).send({ terminalId }).expect(200)).body as Json).challenge as string;
    token = ((await request(server()).post('/terminals/auth/token').set('X-Forwarded-For', ip)
      .send({ challenge, signature: signText(challengeMessage(challenge)) }).expect(200)).body as Json).accessToken as string;
    sessionId = uuidV7();
    await push([{ kind: 'cash_session_open', payload: { id: sessionId, operator_id: OPERATOR_ID, opened_at: new Date().toISOString(), opening_float: 0 } }]).expect(200);
  });

  afterAll(async () => {
    await admin('delete', `/flow-keys/${CENTRO}`);
    service.useFlow(null);
    orders.useFlow(null);
    await app.close();
    await new Promise((resolve) => flow.close(resolve));
  });

  it('chave: formato, permissão e conferência no Flow antes de guardar; a lista mostra só o começo', async () => {
    service.useFlow(null);
    expect(((await admin('get', '/flow-keys').expect(200)).body as Json).configured).toBe(false);
    expect(codeOf(await admin('put', `/flow-keys/${CENTRO}`).send({ key: KEY }).expect(409))).toBe('FA670');
    service.useFlow(base);
    const before = received.length;
    expect(codeOf(await admin('put', `/flow-keys/${CENTRO}`).send({ key: 'flw_curta' }).expect(422))).toBe('FA669');
    expect(codeOf(await admin('put', `/flow-keys/${CENTRO}`).send({ key: 12 }).expect(422))).toBe('FA669');
    expect(codeOf(await admin('put', `/flow-keys/${CENTRO}`, OPERATOR_EMAIL).send({ key: KEY }).expect(403))).toBe('FA002');
    expect(received.length).toBe(before);
    expect(codeOf(await admin('put', `/flow-keys/${CENTRO}`).send({ key: REFUSED_KEY }).expect(422))).toBe('FA671');
    service.useFlow('http://127.0.0.1:1');
    expect(codeOf(await admin('put', `/flow-keys/${CENTRO}`).send({ key: KEY }).expect(503))).toBe('FA672');
    service.useFlow(base);
    expect((await admin('put', `/flow-keys/${CENTRO}`).send({ key: ` ${KEY} ` }).expect(200)).body).toEqual({ keyPrefix: 'flw_chav' });
    expect(received.at(-1)).toMatchObject({ method: 'GET', path: '/api/erp/v1/ping', auth: `Bearer ${KEY}` });
    const list = (await admin('get', '/flow-keys').expect(200)).body as Json;
    expect(list.configured).toBe(true);
    expect(list.branches.find((b: Json) => b.branch_id === CENTRO)).toMatchObject({ key_prefix: 'flw_chav', refused_until: null });
    expect(JSON.stringify(list)).not.toContain(KEY);
    expect(((await admin('get', '/flow-keys', OPERATOR_EMAIL).expect(200)).body as Json).branches).toEqual([]);
    // Cifrada no banco, com o contexto da filial.
    const [stored] = await asMigrator<{ encrypted_key: Buffer }>('SELECT encrypted_key FROM branch_flow_key WHERE branch_id = $1 AND deleted_at IS NULL', [CENTRO]);
    expect(stored.encrypted_key.toString('utf8')).not.toContain('flw_');
  });

  it('a rotina envia a entrega com o id do Suri; o número do Flow aparece na venda', async () => {
    const { saleId, deliveryId } = await soldWithDelivery();
    reply = () => ({ status: 201, body: { id: 'ENT-555' } });
    const before = received.length;
    expect(await service.sendDue()).toBeGreaterThanOrEqual(1);
    const sent = received.slice(before).find((r) => r.body?.id === deliveryId)!;
    expect(sent).toMatchObject({
      method: 'POST', path: '/api/erp/v1/deliveries', auth: `Bearer ${KEY}`,
      body: {
        id: deliveryId, sale: { total: '25.80', items: [{ quantity: '2' }] }, recipient: { name: 'CLIENTE TESTE', phone: '41999990000' },
        address: 'RUA EXEMPLO, 100 - CENTRO', note: 'TOCAR A CAMPAINHA', paid: true, amount_to_collect: '0.00',
        mode: 'normal', fee: '0.00', payment: { on_delivery: false, methods: [], change_out: '0.00' },
      },
    });
    expect(sent.body!.sale.items[0].description).toEqual(expect.any(String));
    expect(sent.body).not.toHaveProperty('customer');
    expect(await detail(saleId)).toMatchObject({ status: 'sent', external_id: 'ENT-555', attempts: 1, last_error: null });
    // Nada mais na fila: a rodada seguinte não chama o Flow de novo para ela.
    const after = received.length;
    await service.sendDue();
    expect(received.slice(after).filter((r) => r.body?.id === deliveryId)).toEqual([]);
  });

  it('Flow fora do ar tenta de novo; recusa fica na venda com o código curto', async () => {
    const retry = await soldWithDelivery();
    reply = () => ({ status: 503, body: { message: 'Rua Exemplo, 100' } });
    await service.sendDue();
    expect(await detail(retry.saleId)).toMatchObject({ status: 'pending', attempts: 1, last_error: 'HTTP 503' });
    const rejected = await soldWithDelivery();
    reply = () => ({ status: 422, body: { code: 'INVALID_ADDRESS', detail: 'Rua Exemplo' } });
    await service.sendDue();
    expect(await detail(rejected.saleId)).toMatchObject({ status: 'failed', last_error: 'HTTP 422 INVALID_ADDRESS' });
    // A que estava esperando volta quando a espera vence.
    await asMigrator('UPDATE sale_delivery SET next_attempt_at = now() WHERE id = $1', [retry.deliveryId]);
    reply = () => ({ status: 200, body: { id: 'ENT-556' } });
    await service.sendDue();
    expect(await detail(retry.saleId)).toMatchObject({ status: 'sent', external_id: 'ENT-556', attempts: 2, last_error: null });
  });

  it('venda cancelada depois do envio: a rotina cancela no Flow', async () => {
    const { saleId, deliveryId } = await soldWithDelivery();
    reply = () => ({ status: 201, body: { id: 'ENT/700' } });
    await service.sendDue();
    await asMigrator("UPDATE sale SET canceled_at = now(), cancel_reason = 'Cliente desistiu da compra' WHERE id = $1", [saleId]);
    expect((await detail(saleId)).status).toBe('cancel_pending');
    reply = () => ({ status: 200, body: { status: 'cancelled' } });
    const before = received.length;
    await service.sendDue();
    expect(received.slice(before)).toContainEqual({ method: 'POST', path: '/api/erp/v1/deliveries/ENT%2F700/cancel', auth: `Bearer ${KEY}`, body: { reason: 'sale_cancelled' } });
    expect(await detail(saleId)).toMatchObject({ status: 'cancel_sent', external_id: 'ENT/700' });
    expect(deliveryId).toEqual(expect.any(String));
  });

  it('chave recusada no envio: a filial para e a lista mostra até quando', async () => {
    const { saleId } = await soldWithDelivery();
    reply = () => ({ status: 401, body: { code: 'BAD_KEY' } });
    await service.sendDue();
    expect(await detail(saleId)).toMatchObject({ status: 'pending', attempts: 0, last_error: 'HTTP 401 BAD_KEY' });
    const list = (await admin('get', '/flow-keys').expect(200)).body as Json;
    expect(list.branches.find((b: Json) => b.branch_id === CENTRO).refused_until).toEqual(expect.any(String));
    // Parada: a rodada não chama o Flow.
    const before = received.length;
    await service.sendDue();
    expect(received.length).toBe(before);
    // Chave trocada: volta a enviar.
    reply = () => ({ status: 201, body: { id: 'ENT-801' } });
    await admin('put', `/flow-keys/${CENTRO}`).send({ key: KEY }).expect(200);
    await service.sendDue();
    expect(await detail(saleId)).toMatchObject({ status: 'sent', external_id: 'ENT-801' });
  });
  // ===== 9F-3b: pedidos do Flow e avisos =====

  const due = () => asMigrator('UPDATE branch_flow_key SET orders_due_at = now() WHERE branch_id = $1 AND deleted_at IS NULL', [CENTRO]);
  const acks = (from: number) => received.slice(from).filter((r) => r.path.endsWith('/ack'));
  const branchRow = async () => (((await admin('get', '/flow-keys').expect(200)).body as Json).branches as Json[]).find((b) => b.branch_id === CENTRO)!;
  const quoteOf = async (externalId: string) =>
    (await asMigrator<{ id: string; code: string; status: string }>("SELECT id, code, status FROM quote WHERE source = 'flow' AND external_id = $1", [externalId]))[0];
  const order = async (overrides: Json = {}) => {
    const [product] = await asMigrator<{ code: string }>('SELECT code::text AS code FROM product WHERE id = $1', [DIPIRONA]);
    return {
      id: `PED-${randomInt(1e9)}`, status: 'new', fulfillment: 'delivery', delivery_address: 'Rua Exemplo, 50 - Centro', prepaid: false,
      note: null, customer: { name: 'Cliente Exemplo', document: null, phone: '41988880000', email: null },
      items: [{ barcode: null, product_code: product.code, quantity: '1', unit_price: '12.90' }],
      ...overrides,
    };
  };
  const hook = (body: Json | string, options: { key?: string; at?: number; branch?: string; signature?: string } = {}) => {
    const raw = typeof body === 'string' ? body : JSON.stringify(body);
    const timestamp = String(options.at ?? Math.floor(Date.now() / 1000));
    const signature = options.signature ?? `sha256=${createHmac('sha256', options.key ?? KEY).update(`${timestamp}.${raw}`).digest('hex')}`;
    return request(server()).post(`/integrations/flow/branches/${options.branch ?? CENTRO}/webhook`).set('X-Forwarded-For', ip)
      .set('Content-Type', 'application/json').set('X-Flow-Timestamp', timestamp).set('X-Flow-Signature', signature).send(raw);
  };

  it('pedidos pendentes viram orçamento F e são confirmados; recusado vai com o motivo para a tela', async () => {
    const good = await order();
    const unknown = await order({ items: [{ barcode: '7890000000000', quantity: '1' }] });
    pending = [good, unknown, { id: 'SEM-SITUACAO' }];
    await due();
    const before = received.length;
    expect(await orders.pollDue()).toBeGreaterThanOrEqual(1);
    expect(received.slice(before).find((r) => r.path === '/api/erp/v1/orders?status=pending')).toMatchObject({ method: 'GET', auth: `Bearer ${KEY}` });
    const quote = await quoteOf(good.id);
    expect(quote.code).toMatch(/^F\d{6}$/);
    expect(acks(before)).toEqual([
      { method: 'POST', path: `/api/erp/v1/orders/${good.id}/ack`, auth: `Bearer ${KEY}`, body: { quote_code: quote.code, result: 'created' } },
      { method: 'POST', path: `/api/erp/v1/orders/${unknown.id}/ack`, auth: `Bearer ${KEY}`, body: { quote_code: null, result: 'rejected' } },
    ]);
    // O pedido sem situação não foi confirmado: a tela mostra que a busca teve problema.
    expect(await branchRow()).toMatchObject({ orders_error: 'invalid_response' });
    const list = (await admin('get', '/flow-keys').expect(200)).body as Json;
    expect((list.rejections as Json[]).find((r) => r.external_id === unknown.id)).toMatchObject({ branch_id: CENTRO, error_code: 'FA663', error_detail: 'Item 1.' });

    // Fora da vez: a rodada não busca de novo.
    const idle = received.length;
    await orders.pollDue();
    expect(received.length).toBe(idle);

    // Confirmação perdida: o pedido volta, o orçamento é o mesmo e a confirmação é refeita.
    pending = [good];
    ackReply = () => ({ status: 500, body: {} });
    await due();
    await orders.pollDue();
    expect((await branchRow()).orders_error).toBe('HTTP 500');
    ackReply = () => ({ status: 200, body: {} });
    await due();
    const again = received.length;
    await orders.pollDue();
    expect(acks(again).map((r) => r.body)).toEqual([{ quote_code: quote.code, result: 'created' }]);
    expect((await asMigrator<{ n: number }>('SELECT count(*)::int AS n FROM quote WHERE external_id = $1', [good.id]))[0].n).toBe(1);
    expect(await branchRow()).toMatchObject({ orders_error: null });

    // Cancelado no Flow: o orçamento aberto é cancelado.
    pending = [{ ...good, status: 'cancelled' }];
    await due();
    const cancel = received.length;
    await orders.pollDue();
    expect(acks(cancel).map((r) => r.body)).toEqual([{ quote_code: quote.code, result: 'cancelled' }]);
    expect((await quoteOf(good.id)).status).toBe('cancelled');
    pending = [];
  });

  it('aviso assinado: situação da entrega na venda; pedido novo antecipa a busca', async () => {
    const { saleId, deliveryId } = await soldWithDelivery();
    reply = () => ({ status: 201, body: { id: 'ENT-900' } });
    await service.sendDue();
    const at = new Date().toISOString();
    expect((await hook({ event: 'delivery.status', delivery_id: deliveryId, status: 'out_for_delivery', at }).expect(200)).body).toEqual({ status: 'ok' });
    const shown = await detail(saleId);
    expect(shown.flow_status).toBe('out_for_delivery');
    expect(new Date(shown.flow_status_at as string).toISOString()).toBe(at);
    // Entrega que não é desta filial: aceito, sem mudar nada. Evento novo: ignorado.
    expect((await hook({ event: 'delivery.status', delivery_id: uuidV7(), status: 'delivered', at }).expect(200)).body).toEqual({ status: 'ignored' });
    expect((await hook({ event: 'algo.novo' }).expect(200)).body).toEqual({ status: 'ignored' });

    await asMigrator("UPDATE branch_flow_key SET orders_due_at = now() + interval '2 minutes' WHERE branch_id = $1 AND deleted_at IS NULL", [CENTRO]);
    await hook({ event: 'order.created', order_id: 'PED-9001' }).expect(200);
    const [row] = await asMigrator<{ due: boolean }>('SELECT orders_due_at <= now() AS due FROM branch_flow_key WHERE branch_id = $1 AND deleted_at IS NULL', [CENTRO]);
    expect(row.due).toBe(true);
  });

  it('aviso recusado: assinatura errada, fora do horário, filial sem chave; fora do formato', async () => {
    const body = { event: 'order.created', order_id: 'PED-1' };
    expect(codeOf(await hook(body, { key: 'flw_outra_chave_qualquer_01' }).expect(401))).toBe('FA674');
    expect(codeOf(await hook(body, { at: Math.floor(Date.now() / 1000) - 600 }).expect(401))).toBe('FA674');
    expect(codeOf(await hook(body, { signature: 'sha256=abc' }).expect(401))).toBe('FA674');
    expect(codeOf(await hook(body, { branch: uuidV7() }).expect(401))).toBe('FA674');
    expect(codeOf(await hook(body, { branch: 'nao-e-uuid' }).expect(401))).toBe('FA674');
    // JSON quebrado não passa nem do leitor do corpo.
    expect(codeOf(await hook('{quebrado').expect(400))).toBe('FA007');
    expect(codeOf(await hook({ event: 'delivery.status', delivery_id: uuidV7(), status: 'sumiu', at: new Date().toISOString() }).expect(400))).toBe('FA675');
    expect(codeOf(await hook({ event: 'delivery.status', delivery_id: 'x', status: 'delivered', at: new Date().toISOString() }).expect(400))).toBe('FA675');
  });
  it('separação (contrato v3): avisos do pedido na ordem; o cliente responde a alteração pelo aviso assinado', async () => {
    const placed = await order();
    pending = [placed];
    await due();
    await orders.pollDue();
    pending = [];
    const quote = await quoteOf(placed.id);
    const terminal = (path: string, body: Json) =>
      request(server()).post(`/terminals/separation/${quote.id}/${path}`).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${token}`).send(body);
    expect((await terminal('claim', { userId: ADMIN_ID }).expect(200)).body).toEqual({ status: 'separating', taken_over: false });
    const listed = (await request(server()).get('/terminals/separation').query({ userId: ADMIN_ID, statuses: 'separating' })
      .set('X-Forwarded-For', ip).set('Authorization', `Bearer ${token}`).expect(200)).body as Json[];
    expect(listed.map((r) => r.id)).toContain(quote.id);
    // 1 virou 2: vai ao cliente.
    const concluded = (await terminal('conclude', { userId: ADMIN_ID, items: [{ product_id: DIPIRONA, quantity: '2' }], complete: true }).expect(200)).body as Json;
    expect(concluded.status).toBe('awaiting_customer');
    expect(codeOf(await terminal('conclude', { userId: ADMIN_ID, items: [], complete: true }).expect(422))).toBe('FA715');

    // Flow sem a rota ainda: tenta de novo, e o aviso seguinte do pedido espera.
    reply = () => ({ status: 404, body: {} });
    let before = received.length;
    await service.sendDue();
    const statusPath = `/api/erp/v1/orders/${placed.id}/status`;
    expect(received.slice(before).filter((r) => r.path.startsWith('/api/erp/v1/orders/')).map((r) => r.path)).toEqual([statusPath]);
    await asMigrator("UPDATE channel_order_notice SET next_attempt_at = now() WHERE quote_id = $1 AND status = 'pending'", [quote.id]);
    reply = () => ({ status: 200, body: {} });
    before = received.length;
    await service.sendDue();
    await service.sendDue();
    const sent = received.slice(before).filter((r) => r.path.startsWith('/api/erp/v1/orders/'));
    expect(sent.map((r) => [r.method, r.path, r.auth])).toEqual([
      ['POST', statusPath, `Bearer ${KEY}`],
      ['POST', `/api/erp/v1/orders/${placed.id}/changes`, `Bearer ${KEY}`],
    ]);
    expect(sent[0].body).toMatchObject({ status: 'separating', quote_code: quote.code, at: expect.any(String) });
    expect(sent[1].body).toMatchObject({
      change_id: concluded.proposal_id, quote_code: quote.code, total_before: 12.9, total_after: 25.8,
      original: [expect.objectContaining({ quantity: 1, total: 12.9 })],
      proposed: [expect.objectContaining({ quantity: 2, total: 25.8 })],
    });

    // A resposta: fora do formato, de outra alteração, aceita, e de novo (já resolvida).
    const answer = (extra: Json) => hook({ event: 'order.change_answered', order_id: placed.id, change_id: concluded.proposal_id, accepted: true, ...extra });
    expect(codeOf(await answer({ accepted: 'sim' }).expect(400))).toBe('FA675');
    expect(codeOf(await answer({ change_id: 'x' }).expect(400))).toBe('FA675');
    expect(codeOf(await answer({ order_id: '' }).expect(400))).toBe('FA675');
    expect((await answer({ change_id: uuidV7() }).expect(200)).body).toEqual({ status: 'ignored' });
    expect((await answer({}).expect(200)).body).toEqual({ status: 'ok' });
    expect((await answer({}).expect(200)).body).toEqual({ status: 'ignored' });
    const [separation] = await asMigrator<{ status: string }>('SELECT status FROM quote_separation WHERE quote_id = $1', [quote.id]);
    expect(separation.status).toBe('ready');
    before = received.length;
    await service.sendDue();
    expect(received.slice(before).filter((r) => r.path === statusPath).map((r) => (r.body as Json).status)).toEqual(['ready']);
    const notices = await asMigrator<{ kind: string; status: string }>('SELECT kind, status FROM channel_order_notice WHERE quote_id = $1 ORDER BY created_at', [quote.id]);
    expect(notices).toEqual([{ kind: 'separating', status: 'sent' }, { kind: 'change', status: 'sent' }, { kind: 'ready', status: 'sent' }]);
  });

  it('tela do Flow: avisos dos pedidos por filial; a trava por filial não existe mais', async () => {
    const row = (((await admin('get', '/flow-keys').expect(200)).body as Json).separation as Json[]).find((s) => s.branch_id === CENTRO)!;
    expect(row).toEqual({ branch_id: CENTRO, notices_waiting: expect.any(Number), notices_failed: expect.any(Number) });
    await admin('put', `/flow-keys/${CENTRO}/separation`).send({ enabled: true }).expect(404);
  });

  it('problema da entrega: aviso assinado grava e apaga; corrigir endereço manda ao Flow com o CNPJ e trata as respostas', async () => {
    const { saleId, deliveryId } = await soldWithDelivery();
    reply = () => ({ status: 201, body: { id: 'FE-11' } });
    await service.sendDue();
    const [sent] = await asMigrator<{ external_id: string }>('SELECT external_id FROM sale_delivery WHERE id = $1', [deliveryId]);
    const flowId = sent.external_id;
    const problem = { code: 'ADDRESS_NOT_FOUND', fixed_in: 'farmaerp', message: 'O endereço do cliente não foi encontrado no mapa.', fix: 'Confira a rua e o número.' };
    expect(codeOf(await hook({ event: 'delivery.problem', delivery_id: 'x', flow_id: flowId, at: new Date().toISOString(), problem }).expect(400))).toBe('FA675');
    expect(codeOf(await hook({ event: 'delivery.problem', delivery_id: deliveryId, flow_id: flowId, at: new Date().toISOString(), problem: 'x' }).expect(400))).toBe('FA675');
    expect((await hook({ event: 'delivery.problem', delivery_id: deliveryId, flow_id: 'FE-0', at: new Date().toISOString(), problem }).expect(200)).body).toEqual({ status: 'ignored' });
    expect((await hook({ event: 'delivery.problem', delivery_id: deliveryId, flow_id: flowId, at: new Date(Date.now() - 1000).toISOString(), problem }).expect(200)).body).toEqual({ status: 'ok' });
    expect((await detail(saleId)).problem).toMatchObject({ code: 'ADDRESS_NOT_FOUND', fixed_in: 'farmaerp' });

    const terminal = (body: Json) => request(server()).post(`/terminals/deliveries/${deliveryId}/address`).set('X-Forwarded-For', ip)
      .set('Authorization', `Bearer ${token}`).send({ userId: ADMIN_ID, ...body });
    const address = 'Avenida Fredolin Wolf, 1234, Pilarzinho, Curitiba, PR, 82115-000';
    expect(codeOf(await terminal({ address: 'Rua' }).expect(422))).toBe('FA012');
    // O Flow recusa: cancelada, não achada, endereço inválido ou sem resposta. Nada muda.
    for (const [status, body, code] of [[409, { code: 'CANCELLED' }, 'FA013'], [404, { code: 'NOT_FOUND' }, 'FA014'], [422, { code: 'INVALID_ADDRESS' }, 'FA012'], [500, {}, 'FA015']] as const) {
      reply = () => ({ status, body });
      expect(codeOf(await terminal({ address }))).toBe(code);
    }
    expect((await detail(saleId)).problem).not.toBeNull();
    // Aceito: o Flow recebe a linha e o CNPJ; a entrega fica com o endereço novo, sem o aviso.
    reply = () => ({ status: 200, body: { id: flowId } });
    const before = received.length;
    expect((await terminal({ address, reference: 'Apto 12. Ref.: Portão azul' }).expect(200)).body).toEqual({ outcome: 'sent' });
    const call = received.slice(before).find((r) => r.path.endsWith('/address'))!;
    expect(call).toMatchObject({ method: 'POST', path: `/api/erp/v1/deliveries/${flowId}/address`, auth: `Bearer ${KEY}`, cnpj: '11222333000181', body: { address } });
    const shown = await detail(saleId);
    expect(shown).toMatchObject({ address: address.toUpperCase(), reference: 'APTO 12. REF.: PORTÃO AZUL', problem: null });
    expect((shown.address_changes as Json[]).map((c) => c.outcome)).toEqual(['sent']);
    // Sem problema a corrigir: recusa sem chamar o Flow.
    expect(codeOf(await terminal({ address }).expect(409))).toBe('FA011');
    // A loja já chamou o entregador: guarda e tira o aviso.
    await hook({ event: 'delivery.problem', delivery_id: deliveryId, flow_id: flowId, at: new Date().toISOString(), problem }).expect(200);
    reply = () => ({ status: 409, body: { code: 'ALREADY_ASSIGNED' } });
    expect((await terminal({ address }).expect(200)).body).toEqual({ outcome: 'already_assigned' });
    expect((await detail(saleId)).problem).toBeNull();
    // Voltou a andar: problem null apaga.
    await hook({ event: 'delivery.problem', delivery_id: deliveryId, flow_id: flowId, at: new Date().toISOString(), problem: null }).expect(200);
    reply = () => ({ status: 201, body: { id: `ENT-${randomInt(1e6)}` } });
  });

  it('produto da taxa de entrega pelo código; código errado ou que não existe é recusado', async () => {
    const [product] = await asMigrator<{ code: string }>('SELECT code::text AS code FROM product WHERE id = $1', [DIPIRONA]);
    const call = (body: Json, email = ADMIN_EMAIL) => request(server()).put('/admin/delivery-settings').set('X-Forwarded-For', ip)
      .set('Authorization', `Bearer ${sessions.get(email)}`).send(body);
    expect((await call({ productCode: product.code }).expect(200)).body).toMatchObject({ fee_product_id: DIPIRONA, fee_product_code: Number(product.code) });
    expect(((await admin('get', '/delivery-settings').expect(200)).body as Json).fee_product_id).toBe(DIPIRONA);
    expect(codeOf(await call({ productCode: 'abc' }).expect(422))).toBe('FA005');
    expect(codeOf(await call({ productCode: '9999999999' }).expect(404))).toBe('FA006');
    expect(codeOf(await call({ productCode: product.code }, OPERATOR_EMAIL).expect(403))).toBe('FA002');
    expect((await call({ productCode: null }).expect(200)).body).toMatchObject({ fee_product_id: null });
  });
  it('taxa de entrega para o caixa: o Flow calcula; sem a rota, recusa ou fora do formato, o caixa digita', async () => {
    const fee = (body: Json) => request(server()).post('/terminals/flow/delivery-fee').set('X-Forwarded-For', ip)
      .set('Authorization', `Bearer ${token}`).send(body);
    const body = { total: '57.80', paymentType: 'cash', mode: 'express', address: 'Rua Exemplo, 100 - Centro' };
    reply = (path) => path === '/api/erp/v1/delivery-fee' ? { status: 200, body: { fee: '7.50' } } : { status: 404, body: {} };
    const before = received.length;
    const first = await fee(body);
    expect(first.body).toEqual({ fee: '7.50' });
    expect(received.slice(before)).toContainEqual({
      method: 'POST', path: '/api/erp/v1/delivery-fee', auth: `Bearer ${KEY}`,
      body: { total: '57.80', payment_type: 'cash', mode: 'express', address: 'Rua Exemplo, 100 - Centro' },
    });
    reply = () => ({ status: 404, body: {} });
    expect(codeOf(await fee(body).expect(503))).toBe('FA684');
    reply = () => ({ status: 200, body: { fee: 'grátis' } });
    expect(codeOf(await fee(body).expect(503))).toBe('FA684');
    expect(codeOf(await fee({ ...body, paymentType: 'fiado' }).expect(422))).toBe('FA005');
    expect(codeOf(await fee({ ...body, total: '-1' }).expect(422))).toBe('FA005');
    service.useFlow(null);
    expect(codeOf(await fee(body).expect(409))).toBe('FA670');
    service.useFlow(base);
  });
  it('controle de entregas no caixa: lista, iniciar a baixa e concluir pela sincronização', async () => {
    const saleId = uuidV7();
    const sale = {
      id: saleId, number: number + offset++, cash_session_id: sessionId, operator_id: OPERATOR_ID, customer_id: null,
      sold_at: new Date().toISOString(), fiscal_model: '65',
      items: [{ id: uuidV7(), line: 1, product_id: DIPIRONA, quantity: 2, unit_price: 12.9, discount: 0, total: 25.8 }],
      payments: [{ id: uuidV7(), method: 'cash', amount: 25.8, change: 0 }], subtotal: 25.8, discount_total: 0, total: 25.8,
    };
    const delivery = { sale_id: saleId, address: 'Rua Exemplo, 100 - Centro', payment_on_delivery: true, change_for: '50.00', mode: 'express', fee: '0.00' };
    expect(((await push([{ kind: 'sale', payload: sale }, { kind: 'sale_delivery', payload: delivery }]).expect(200)).body.results as Json[])
      .map((r) => r.status)).toEqual(['applied', 'applied']);
    const terminal = (method: 'get' | 'post', path: string) =>
      request(server())[method](`/terminals/deliveries${path}`).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${token}`);
    const list = (await terminal('get', '').expect(200)).body as Json;
    const item = (list.deliveries as Json[]).find((d) => d.sale_id === saleId)!;
    expect(item).toMatchObject({ payment_on_delivery: true, due: 25.8, change_out: 24.2, mode: 'express', settled_at: null });
    expect((await terminal('post', `/${item.id}/claim`).send({ cashSessionId: sessionId }).expect(200)).body)
      .toMatchObject({ id: item.id, settle_session_id: sessionId, due: 25.8 });
    expect(codeOf(await terminal('post', `/${item.id}/claim`).send({ cashSessionId: 'x' }).expect(422))).toBe('FA005');
    const settled = (await push([{ kind: 'delivery_settlement', payload: {
      sale_delivery_id: item.id, cash_session_id: sessionId, operator_id: OPERATOR_ID, settled_at: new Date().toISOString(),
      receipts: [{ method: 'pix', amount: '25.80' }],
    } }]).expect(200)).body.results as Json[];
    expect(settled.map((r) => r.status)).toEqual(['applied']);
    expect(await detail(saleId)).toMatchObject({ payment_on_delivery: true, due: 25.8, receipts: [{ method: 'pix', amount: 25.8 }] });
    expect(codeOf(await terminal('post', `/${item.id}/claim`).send({ cashSessionId: sessionId }).expect(409))).toBe('FA687');
  });

  it('avisos ao Flow: aceita com a nota autorizada, finalizada com a baixa; sem resposta tenta de novo', async () => {
    // Esvazia a fila (as entregas dos outros testes vão com números próprios).
    reply = () => ({ status: 201, body: { id: `ENT-${randomInt(1e9)}` } });
    await service.sendDue();
    const external = `ENT-${Date.now()}`;
    const saleId = uuidV7();
    const sale = {
      id: saleId, number: number + offset++, cash_session_id: sessionId, operator_id: OPERATOR_ID, customer_id: null,
      sold_at: new Date().toISOString(), fiscal_model: '65',
      items: [{ id: uuidV7(), line: 1, product_id: DIPIRONA, quantity: 1, unit_price: 30, discount: 0, total: 30 }],
      payments: [{ id: uuidV7(), method: 'cash', amount: 20, change: 0 }, { id: uuidV7(), method: 'debit_card', amount: 10, change: 0 }],
      subtotal: 30, discount_total: 0, total: 30,
    };
    const delivery = { sale_id: saleId, address: 'Rua Exemplo, 100 - Centro', payment_on_delivery: true, change_for: '50.00', mode: 'express', fee: '0.00', reference: 'Casa azul' };
    expect(((await push([{ kind: 'sale', payload: sale }, { kind: 'sale_delivery', payload: delivery }]).expect(200)).body.results as Json[])
      .map((r) => r.status)).toEqual(['applied', 'applied']);
    const [{ id: deliveryId }] = await asMigrator<{ id: string }>('SELECT id FROM sale_delivery WHERE sale_id = $1', [saleId]);
    reply = () => ({ status: 201, body: { id: external } });
    let before = received.length;
    await service.sendDue();
    // Vai com o pagamento combinado e o troco que o entregador leva.
    expect(received.slice(before).find((r) => r.body?.id === deliveryId)!.body).toMatchObject({
      paid: false, amount_to_collect: '30.00', mode: 'express', reference: 'CASA AZUL',
      payment: { on_delivery: true, change_for: '50.00', change_out: '30.00', methods: [{ method: 'cash', amount: '20.00' }, { method: 'debit_card', amount: '10.00' }] },
    });
    // Sem nota autorizada, nada a avisar.
    const statusCalls = (from: number) => received.slice(from).filter((r) => r.path === `/api/erp/v1/deliveries/${external}/status`);
    expect(statusCalls(before)).toEqual([]);
    const authorizedAt = new Date(Date.now() - 30_000);
    await asMigrator(
      `INSERT INTO fiscal_document (economic_group_id, branch_id, terminal_id, sale_id, model, series, number, access_key, environment, emission_type, status, xml, emitted_at, protocol, authorized_at)
       SELECT s.economic_group_id, s.branch_id, s.terminal_id, s.id, '65', 1, $2, $3, 2, 1, 'authorized', $4, $5, '135260000000009', $5 FROM sale s WHERE s.id = $1`,
      [saleId, randomInt(1, 999_999_999), Array.from({ length: 44 }, () => randomInt(10)).join(''), `<nfeProc versao="4.00">${'x'.repeat(200)}</nfeProc>`, authorizedAt],
    );
    before = received.length;
    await service.sendDue();
    expect(statusCalls(before)).toEqual([{ method: 'POST', path: `/api/erp/v1/deliveries/${external}/status`, auth: `Bearer ${KEY}`, body: { status: 'accepted', at: authorizedAt.toISOString() } }]);
    expect((await detail(saleId)).accepted_sent_at).toEqual(expect.any(String));
    // Baixada no caixa; o Flow fora do ar: fica para depois, com o motivo.
    expect(((await push([{ kind: 'delivery_settlement', payload: {
      sale_delivery_id: deliveryId, cash_session_id: sessionId, operator_id: OPERATOR_ID, settled_at: new Date().toISOString(),
      receipts: [{ method: 'cash', amount: '20.00' }, { method: 'debit_card', amount: '10.00' }],
    } }]).expect(200)).body.results as Json[]).map((r) => r.status)).toEqual(['applied']);
    reply = (path) => path.endsWith('/status') ? { status: 503, body: {} } : { status: 201, body: { id: 'ENT-x' } };
    before = received.length;
    await service.sendDue();
    expect(statusCalls(before).map((r) => r.body)).toEqual([{ status: 'finished', at: expect.any(String) }]);
    expect(await detail(saleId)).toMatchObject({ finished_sent_at: null, notice_error: 'HTTP 503' });
    await asMigrator('UPDATE sale_delivery SET notice_next_at = now() WHERE id = $1', [deliveryId]);
    reply = () => ({ status: 200, body: { ok: true } });
    await service.sendDue();
    expect(await detail(saleId)).toMatchObject({ finished_sent_at: expect.any(String), notice_error: null });
  });

  it('romaneio no aviso: código e entregador na venda e no caixa; fora do formato é recusado', async () => {
    const { saleId, deliveryId } = await soldWithDelivery();
    reply = () => ({ status: 201, body: { id: 'ENT-901' } });
    await service.sendDue();
    const at = new Date().toISOString();
    expect((await hook({ event: 'delivery.status', delivery_id: deliveryId, status: 'assigned', at, route: { code: ' R-7 ', driver: 'Carlos' } }).expect(200)).body)
      .toEqual({ status: 'ok' });
    expect(await detail(saleId)).toMatchObject({ flow_status: 'assigned', route_code: 'R-7', driver_name: 'CARLOS' });
    const list = (await request(server()).get('/terminals/deliveries').set('X-Forwarded-For', ip).set('Authorization', `Bearer ${token}`).expect(200)).body as Json;
    expect((list.deliveries as Json[]).find((d) => d.id === deliveryId)).toMatchObject({ route_code: 'R-7', driver_name: 'CARLOS' });
    for (const route of [['R-7'], 'R-7', { code: 7 }, { driver: 'x'.repeat(121) }, { code: 'R'.repeat(41) }]) {
      expect(codeOf(await hook({ event: 'delivery.status', delivery_id: deliveryId, status: 'assigned', at, route }).expect(400))).toBe('FA675');
    }
  });

  describe('lista de produtos para o Flow (seção 6)', () => {
    const SUL = '019a0000-0000-7000-8000-000000000006';
    const SUL_KEY = 'flw_chave_da_loja_sul_0001';
    // Três produtos com preço, além dos do seed, para a paginação.
    beforeAll(async () => {
      for (let i = 0; i < 3; i += 1) {
        const base = String(randomInt(1e11)).padStart(12, '0');
        const sum = [...base].reverse().reduce((total, c, index) => total + Number(c) * (index % 2 === 0 ? 3 : 1), 0);
        const created = (await admin('post', '/products').send({ displayName: `Produto Flow ${i} ${randomInt(1e6)}`, barcode: `${base}${(10 - (sum % 10)) % 10}` }).expect(201)).body as Json;
        await admin('post', `/products/${created.id as string}/prices`).send({ price: 5 + i }).expect(201);
      }
    });
    const products = (options: { query?: string; key?: string; at?: number; branch?: string; signature?: string } = {}) => {
      const timestamp = String(options.at ?? Math.floor(Date.now() / 1000));
      const signature = options.signature ?? `sha256=${createHmac('sha256', options.key ?? KEY).update(`${timestamp}.`).digest('hex')}`;
      return request(server()).get(`/integrations/flow/branches/${options.branch ?? CENTRO}/products${options.query ?? ''}`)
        .set('X-Forwarded-For', ip).set('X-Flow-Timestamp', timestamp).set('X-Flow-Signature', signature);
    };

    it('assinatura certa: produtos da filial no formato do contrato, decimais com ponto', async () => {
      const response = await products({ query: '?limit=1000' }).expect(200);
      expect(response.headers['content-type']).toMatch(/^application\/json/);
      expect(response.headers['cache-control']).toBe('no-store');
      const body = response.body as Json;
      expect(body.next_cursor).toBeNull();
      const list = body.products as Json[];
      expect(list.length).toBeGreaterThan(2);
      const [dipirona] = await asMigrator<{ code: string }>('SELECT code::text AS code FROM product WHERE id = $1', [DIPIRONA]);
      expect(list.find((p) => p.code === dipirona.code)).toMatchObject({ code: dipirona.code, name: expect.any(String), price: '12.90' });
      for (const product of list) {
        expect(Object.keys(product).every((k) => ['code', 'barcode', 'name', 'price', 'list_price', 'previous_price', 'unit', 'category', 'stock', 'manufacturer', 'active_ingredient', 'updated_at'].includes(k))).toBe(true);
        expect(product.updated_at).toMatch(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/);
        expect(product.code).toMatch(/^[1-9]\d*$/);
        expect(product.price).toMatch(/^\d+\.\d{2}$/);
        expect(product.stock).toMatch(/^-?\d+(\.\d+)?$/);
        if (product.list_price !== undefined) expect(Number(product.list_price)).toBeGreaterThan(Number(product.price));
      }
      const codes = list.map((p) => Number(p.code));
      expect(codes).toEqual([...codes].sort((x, y) => x - y));
    });

    it('paginação: next_cursor até a última página, sem repetir nem pular', async () => {
      const all = (((await products().expect(200)).body as Json).products as Json[]).map((p) => p.code as string);
      const seen: string[] = [];
      const cursors = new Set<string>();
      let query = '?limit=2';
      for (let i = 0; i < 100; i += 1) {
        const body = (await products({ query }).expect(200)).body as Json;
        seen.push(...(body.products as Json[]).map((p) => p.code as string));
        if (body.next_cursor === null) break;
        expect(cursors.has(body.next_cursor as string)).toBe(false);
        cursors.add(body.next_cursor as string);
        query = `?limit=2&cursor=${encodeURIComponent(body.next_cursor as string)}`;
      }
      expect(seen).toEqual(all);
      expect(cursors.size).toBe(Math.ceil(all.length / 2) - 1);
    });

    it('recusa: assinatura errada, chave de outra filial, horário velho, filial sem chave (401); filial inexistente (404)', async () => {
      expect(codeOf(await products({ branch: SUL, key: SUL_KEY }).expect(401))).toBe('FA674');
      service.useFlow(base);
      await admin('put', `/flow-keys/${SUL}`).send({ key: SUL_KEY }).expect(200);
      try {
        await products({ branch: SUL, key: SUL_KEY }).expect(200);
        expect(codeOf(await products({ key: SUL_KEY }).expect(401))).toBe('FA674');
        expect(codeOf(await products({ branch: SUL, key: KEY }).expect(401))).toBe('FA674');
      } finally {
        await admin('delete', `/flow-keys/${SUL}`).expect(200);
      }
      expect(codeOf(await products({ key: 'flw_outra_chave_qualquer_01' }).expect(401))).toBe('FA674');
      expect(codeOf(await products({ at: Math.floor(Date.now() / 1000) - 600 }).expect(401))).toBe('FA674');
      expect(codeOf(await products({ signature: 'sha256=abc' }).expect(401))).toBe('FA674');
      expect(codeOf(await request(server()).get(`/integrations/flow/branches/${CENTRO}/products`).set('X-Forwarded-For', ip).expect(401))).toBe('FA674');
      expect(codeOf(await products({ branch: uuidV7() }).expect(404))).toBe('FA006');
      expect(codeOf(await products({ branch: 'nao-e-uuid' }).expect(404))).toBe('FA006');
    });

    it('limit, cursor e updated_since fora do formato', async () => {
      for (const query of [
        '?limit=0', '?limit=1001', '?limit=abc', '?limit=10&cursor=%21%21', `?cursor=${Buffer.from('abc').toString('base64url')}`, `?cursor=${Buffer.from('0').toString('base64url')}`,
        '?updated_since=ontem', '?updated_since=2026-12-01', '?updated_since=2026-02-30T00:00:00Z', '?updated_since=2026-12-01T03:00:00',
        '?updated_since=infinity', '?updated_since=2026-12-01T03:00:00Z&updated_since=2026-12-02T03:00:00Z',
        '?updated_since=2026-12-01T00%3A00%3A00%2B16%3A00', '?updated_since=2026-12-01T00:00:00-23:59',
        // "+" sem codificar chega como espaço.
        '?updated_since=2026-12-01T00:00:00+03:00',
      ]) {
        expect(codeOf(await products({ query }).expect(422)), query).toBe('FA005');
      }
      // Tudo o que a leitura aceita, o banco também aceita.
      for (const since of ['2026-12-01T03:00:00.000Z', '2026-12-01T03:00Z', '2026-12-01T00:00:00-03:00', '2026-12-01T00:00:00.123456+05:30',
        '2026-12-01T00:00:00+14:00', '2026-12-01T00:00:00-12:00', '0001-01-01T00:00:00Z', '9999-12-31T23:59:59.999999Z']) {
        await products({ query: `?limit=1&updated_since=${encodeURIComponent(since)}` }).expect(200);
      }
    });

    it('updated_since: só o que mudou a partir da hora, com updated_at e previous_price, em páginas', async () => {
      const all = ((await products().expect(200)).body as Json).products as Json[];
      // Os três criados acima só têm o preço da rede; o primeiro e o segundo mudam depois da hora.
      const own = all.filter((p) => (p.name as string).startsWith('PRODUTO FLOW '));
      const untouched = all.filter((p) => !(p.name as string).startsWith('PRODUTO FLOW '));
      expect(own).toHaveLength(3);
      expect(untouched.length).toBeGreaterThan(0);
      const [{ t: cutoff }] = await asMigrator<{ t: string }>(`SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS t`, []);
      const changed = own.slice(0, 2);
      for (const product of changed) {
        const [row] = await asMigrator<{ id: string }>('SELECT id FROM product WHERE code = $1', [product.code]);
        await admin('post', `/products/${row.id}/prices`).send({ price: Number(product.price) + 1 }).expect(201);
      }

      const since = encodeURIComponent(cutoff);
      const list = ((await products({ query: `?updated_since=${since}` }).expect(200)).body as Json).products as Json[];
      expect(list.map((p) => p.code)).toEqual(changed.map((p) => p.code));
      for (const [i, product] of changed.entries()) {
        expect(list[i]).toMatchObject({ price: (Number(product.price) + 1).toFixed(2), previous_price: product.price });
        expect(Date.parse(list[i].updated_at as string)).toBeGreaterThanOrEqual(Date.parse(cutoff) - 1);
      }

      // Mesma lista em páginas de 1, sem repetir nem pular.
      const seen: string[] = [];
      let query = `?limit=1&updated_since=${since}`;
      for (let i = 0; i < 10; i += 1) {
        const body = (await products({ query }).expect(200)).body as Json;
        seen.push(...(body.products as Json[]).map((p) => p.code as string));
        if (body.next_cursor === null) break;
        query = `?limit=1&updated_since=${since}&cursor=${encodeURIComponent(body.next_cursor as string)}`;
      }
      expect(seen).toEqual(list.map((p) => p.code));

      // Hora no futuro: lista vazia.
      expect(((await products({ query: '?updated_since=2999-01-01T00:00:00Z' }).expect(200)).body as Json).products).toEqual([]);
    });
  });

  describe('cliente pelo CPF para o Flow (seção 4b)', () => {
    const cpf = () => {
      const base = Array.from({ length: 9 }, () => randomInt(10));
      if (new Set(base).size === 1) base[0] = (base[0] + 1) % 10;
      const digit = (digits: number[]) => {
        const rest = (digits.reduce((sum, d, i) => sum + d * (digits.length + 1 - i), 0) * 10) % 11;
        return rest === 10 ? 0 : rest;
      };
      const first = digit(base);
      return [...base, first, digit([...base, first])].join('');
    };
    const lookup = (body: Json | string, options: { key?: string; at?: number; branch?: string; signature?: string } = {}) => {
      const raw = typeof body === 'string' ? body : JSON.stringify(body);
      const timestamp = String(options.at ?? Math.floor(Date.now() / 1000));
      const signature = options.signature ?? `sha256=${createHmac('sha256', options.key ?? KEY).update(`${timestamp}.${raw}`).digest('hex')}`;
      return request(server()).post(`/integrations/flow/branches/${options.branch ?? CENTRO}/customers/lookup`).set('X-Forwarded-For', ip)
        .set('Content-Type', 'application/json').set('X-Flow-Timestamp', timestamp).set('X-Flow-Signature', signature).send(raw);
    };
    const newCustomer = async (document: string) =>
      (await asMigrator<{ id: string; code: string }>(
        `INSERT INTO customer (economic_group_id, person_type, document, name, email, phone, postal_code, street, street_number, district, city, state)
         SELECT c.economic_group_id, 'individual', $2, 'Cliente Flow', 'cliente@flow.test', '43999990000', '86160000', 'Rua A', '50', 'Centro', 'Porecatu', 'PR'
           FROM branch b JOIN company c ON c.id = b.company_id WHERE b.id = $1
         RETURNING id, code::text`, [CENTRO, document],
      ))[0];

    it('achou: código, nome, e-mail, telefones e endereços; não achou ou apagado: null', async () => {
      const document = cpf();
      const customer = await newCustomer(document);
      const response = await lookup({ document }).expect(200);
      expect(response.headers['cache-control']).toBe('no-store');
      expect(response.body).toEqual({
        customer: {
          code: customer.code, name: 'CLIENTE FLOW', email: 'cliente@flow.test',
          phones: [{ number: '43999990000', label: 'mobile', whatsapp: true }],
          addresses: [{ label: 'home', postal_code: '86160000', street: 'RUA A', number: '50', complement: null, district: 'CENTRO', city: 'PORECATU', state: 'PR', reference: null }],
        },
      });
      expect((await lookup({ document: cpf() }).expect(200)).body).toEqual({ customer: null });
      await asMigrator('UPDATE customer SET deleted_at = now() WHERE id = $1', [customer.id]);
      expect((await lookup({ document }).expect(200)).body).toEqual({ customer: null });
    });

    it('recusa: assinatura errada, horário velho, filial inexistente (401); documento fora do formato (422)', async () => {
      const body = { document: cpf() };
      expect(codeOf(await lookup(body, { key: 'flw_outra_chave_qualquer_01' }).expect(401))).toBe('FA674');
      expect(codeOf(await lookup(body, { at: Math.floor(Date.now() / 1000) - 600 }).expect(401))).toBe('FA674');
      expect(codeOf(await lookup(body, { signature: 'sha256=abc' }).expect(401))).toBe('FA674');
      expect(codeOf(await lookup(body, { branch: uuidV7() }).expect(401))).toBe('FA674');
      for (const bad of [{}, { document: 52998224725 }, { document: '529.982.247-25' }, { document: '1234567890' }, { document: '123456789012' }, { document: null }, []]) {
        expect(codeOf(await lookup(bad as Json | string).expect(422))).toBe('FA005');
      }
      // JSON quebrado não passa nem do leitor do corpo, como no webhook.
      expect(codeOf(await lookup('{quebrado').expect(400))).toBe('FA007');
    });

    it('o CPF não vai para o log: nem na busca que acha, nem na que não acha, nem na recusada', async () => {
      const found = cpf();
      await newCustomer(found);
      const missing = cpf();
      const refused = cpf();
      const before = logs.length;
      await lookup({ document: found }).expect(200);
      await lookup({ document: missing }).expect(200);
      await lookup({ document: refused }, { key: 'flw_outra_chave_qualquer_01' }).expect(401);
      await lookup({ document: `${refused}0` }).expect(422);
      const written = logs.slice(before).join('');
      expect(written).toContain('customers/lookup');
      for (const document of [found, missing, refused]) expect(written).not.toContain(document);
    });
  });
});
