// WhatsApp ao fornecedor contra o banco real e o serviço falso: o pedido de compra sai com o resumo
// no texto e o pedido completo em PDF. Nenhum teste fala com o WhatsApp de verdade.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';
import { WEBHOOK_HEADER, webhookToken } from './../src/whatsapp/evolution-client.js';
import { WhatsappService } from './../src/whatsapp/whatsapp.service.js';
import { CONFIG, FakeEvolution, type Json } from './fake-evolution.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const DIPIRONA = '019a0000-0000-7000-8000-000000000027';

/** CNPJ válido e aleatório, com raiz que não é de empresa real conhecida. */
function cnpj(): string {
  const base = `${randomInt(10_000_000, 100_000_000)}0001`;
  const digit = (text: string) => {
    const weights = text.length === 12 ? [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2] : [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2];
    const rest = text.split('').reduce((sum, c, i) => sum + Number(c) * weights[i], 0) % 11;
    return rest < 2 ? 0 : 11 - rest;
  };
  const first = digit(base);
  return `${base}${first}${digit(`${base}${first}`)}`;
}

describe('WhatsApp ao fornecedor contra o banco real', () => {
  let app: INestApplication<App>;
  let service: WhatsappService;
  let evolution: FakeEvolution;
  let branchId: string;
  let supplierId: string;
  const logged: string[] = [];
  const sessions = new Map<string, string>();
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const previous = { ...process.env };
  const call = (method: 'get' | 'post' | 'put', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const messages = async () => (await call('get', '/admin/whatsapp/messages').expect(200)).body as Json[];
  // O relógio anda a partir de agora (a fila cancela mensagem com mais de 48 horas), um minuto por rodada.
  let clock = Date.now();
  const tick = () => {
    clock += 60_000;
    // 23h59 de Brasília fica fora do horário de envio (a janela termina nele): passa para o minuto seguinte.
    if (new Date(clock).toISOString().slice(11, 16) === '02:59') clock += 60_000;
    return service.tick(new Date(clock));
  };

  beforeAll(async () => {
    process.env.WHATSAPP_WORKER = 'off';
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger).useValue(new AppLogger(createPinoLogger(new Writable({ write: (chunk, _e, cb) => { logged.push(String(chunk)); cb(); } })))).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    service = app.get(WhatsappService);
    evolution = new FakeEvolution();
    service.useEvolution(CONFIG, evolution.fetcher);
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
    // Liga o número da primeira filial e deixa enviar o dia inteiro.
    branchId = ((((await call('get', '/admin/whatsapp').expect(200)).body as Json).branches as Json[])[0]).branch_id as string;
    const instance = `suri-${branchId.replaceAll('-', '')}`;
    await call('post', `/admin/whatsapp/${branchId}/connect`).expect(200);
    evolution.instances.get(instance)!.state = 'open';
    await request(app.getHttpServer()).post('/integrations/whatsapp/webhook').set('X-Forwarded-For', ip)
      .set(WEBHOOK_HEADER, webhookToken(CONFIG.apiKey, instance))
      .send({ event: 'connection.update', instance, data: { instance, state: 'open', statusReason: 200, wuid: '554130001000@s.whatsapp.net' } }).expect(200);
    await call('put', `/admin/whatsapp/${branchId}`).send({ hourlyLimit: 100, dailyLimit: 500, intervalSeconds: 5, windowStart: '00:00', windowEnd: '23:59' }).expect(200);
    supplierId = ((await call('post', '/admin/suppliers').send({ cnpj: cnpj(), legalName: 'Distribuidora Zap Ltda', phone: '4133338888' }).expect(201)).body as Json).id as string;
  });

  afterAll(async () => {
    await app.close();
    process.env = previous;
  });

  it('pedido de compra: o rascunho passa a enviado e sai com o resumo e o PDF do pedido', async () => {
    const orderId = ((await call('post', '/admin/purchase-orders').send({ branchId, supplierId, items: [{ productId: DIPIRONA, quantity: 24 }] }).expect(201)).body as Json).id as string;
    expect(codeOf(await call('post', `/admin/purchase-orders/${orderId}/whatsapp`, OPERATOR).expect(404))).toBe('FA006');
    expect((await call('post', `/admin/purchase-orders/${orderId}/whatsapp`).expect(200)).body).toEqual({ status: 'queued' });
    const order = (await call('get', `/admin/purchase-orders/${orderId}`).expect(200)).body as Json;
    expect(order.status).toBe('sent');
    expect((order.events as Json[]).map((event) => event.kind)).toEqual(['created', 'sent', 'whatsapp']);
    expect(codeOf(await call('post', `/admin/purchase-orders/${orderId}/whatsapp`).expect(409))).toBe('FA379');
    const queued = (await messages()).find((m) => m.kind === 'purchase_order') as Json;
    expect(queued).toMatchObject({ status: 'pending', to_phone: '5541****8888', to_name: 'DISTRIBUIDORA ZAP LTDA' });

    expect(await tick()).toEqual({ sent: 1, failed: 0 });
    expect(evolution.sent).toHaveLength(1);
    const [sent] = evolution.sent;
    expect(sent.number).toBe('554133338888');
    expect(sent.text).toContain(`pedido de compra nº ${order.number}`);
    expect(sent.text).toContain('24 un.');
    expect(sent.file).toMatchObject({ name: `Pedido-de-compra-${order.number}.pdf`, mimetype: 'application/pdf' });
    expect(sent.file!.pdf.subarray(0, 5).toString('latin1')).toBe('%PDF-');
    expect(sent.file!.pdf.length).toBeGreaterThan(800);
    expect((await messages()).find((m) => m.id === queued.id)).toMatchObject({ status: 'sent', attempts: 1 });
  });

  it('pedido encerrado não é enviado; fornecedor sem telefone recusa e o pedido continua rascunho', async () => {
    const other = ((await call('post', '/admin/suppliers').send({ cnpj: cnpj(), legalName: 'Sem Telefone Ltda' }).expect(201)).body as Json).id as string;
    const orderId = ((await call('post', '/admin/purchase-orders').send({ branchId, supplierId: other, items: [{ productId: DIPIRONA, quantity: 1 }] }).expect(201)).body as Json).id as string;
    expect(codeOf(await call('post', `/admin/purchase-orders/${orderId}/whatsapp`).expect(422))).toBe('FA377');
    expect(((await call('get', `/admin/purchase-orders/${orderId}`).expect(200)).body as Json).status).toBe('draft');
    await call('post', `/admin/purchase-orders/${orderId}/cancel`).expect(201);
    expect(codeOf(await call('post', `/admin/purchase-orders/${orderId}/whatsapp`).expect(409))).toBe('FA257');
  });

  it('carta de correção: nota sem pendência não tem o que enviar', async () => {
    expect(codeOf(await call('post', '/admin/purchase-invoices/019a0000-0000-7000-8000-00000000ffff/correction/whatsapp').expect(404))).toBe('FA006');
  });

  it('o telefone e o texto das mensagens não vão para o log', () => {
    const all = logged.join('\n');
    for (const secret of ['4133338888', 'pedido de compra nº', CONFIG.apiKey]) expect(all).not.toContain(secret);
  });
});
