// WhatsApp das filiais (Administração › WhatsApp) contra o banco real e um serviço falso: ligar o
// número, enviar a fila no ritmo do banco e receber os avisos de entrega. Nenhum teste fala com o
// WhatsApp de verdade.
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

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const CONFIG = { url: 'http://evolution.test:8080', apiKey: 'chave-de-teste-0123456789', webhookUrl: 'http://api.test:3000' };

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

/** Serviço falso: guarda as conexões em memória e responde como a Evolution API. */
class FakeEvolution {
  readonly instances = new Map<string, { state: 'open' | 'connecting' | 'close'; webhook: Json | null }>();
  readonly sent: { instance: string; number: string; text: string }[] = [];
  down = false;
  /** Resposta do próximo envio: 'ok', 'no_whatsapp', 'closed' ou 'error'. */
  nextSend: 'ok' | 'no_whatsapp' | 'closed' | 'error' = 'ok';
  private counter = 0;

  readonly fetcher = async (url: string, init: RequestInit): Promise<Response> => {
    if (this.down) throw new TypeError('fetch failed');
    const reply = (status: number, body: unknown) => new Response(JSON.stringify(body), { status });
    if ((init.headers as Record<string, string>).apikey !== CONFIG.apiKey) return reply(401, {});
    const { pathname, searchParams } = new URL(url);
    const body = init.body ? (JSON.parse(init.body as string) as Json) : {};
    const [, area, action, name] = pathname.split('/');
    const instance = this.instances.get(name ?? searchParams.get('instanceName') ?? '');
    if (area === 'instance' && action === 'create') {
      if (this.instances.has(body.instanceName)) return reply(403, { status: 403 });
      this.instances.set(body.instanceName, { state: 'connecting', webhook: body.webhook });
      return reply(201, { instance: { instanceName: body.instanceName }, qrcode: { pairingCode: null, code: '2@a', base64: 'data:image/png;base64,QUJD', count: 1 } });
    }
    if (!instance) return reply(404, { status: 404, response: { message: ['The instance does not exist'] } });
    if (area === 'instance' && action === 'connectionState') return reply(200, { instance: { instanceName: name, state: instance.state } });
    if (area === 'instance' && action === 'connect') {
      if (instance.state === 'open') return reply(200, { instance: { instanceName: name, state: 'open' } });
      instance.state = 'connecting';
      return reply(200, { pairingCode: null, code: '2@b', base64: 'data:image/png;base64,REVG', count: 2 });
    }
    if (area === 'instance' && action === 'fetchInstances') return reply(200, [{ name, ownerJid: instance.state === 'open' ? '554130001000@s.whatsapp.net' : null }]);
    if (area === 'instance' && action === 'logout') {
      instance.state = 'close';
      return reply(200, { status: 'SUCCESS' });
    }
    if (area === 'webhook' && action === 'set') {
      instance.webhook = body.webhook;
      return reply(201, {});
    }
    if (area === 'message' && action === 'sendText') {
      const outcome = this.nextSend;
      this.nextSend = 'ok';
      if (outcome === 'no_whatsapp') return reply(400, { status: 400, response: { message: [{ exists: false, jid: `${body.number}@s.whatsapp.net`, number: body.number }] } });
      if (outcome === 'closed') return reply(500, { status: 500, response: { message: 'Error: Connection Closed' } });
      if (outcome === 'error') return reply(500, { status: 500 });
      this.sent.push({ instance: name, number: body.number, text: body.text });
      return reply(201, { key: { remoteJid: `${body.number}@s.whatsapp.net`, fromMe: true, id: `MSG${++this.counter}` }, status: 'PENDING' });
    }
    return reply(404, {});
  };
}

describe('WhatsApp das filiais contra o banco real', () => {
  let app: INestApplication<App>;
  let service: WhatsappService;
  let evolution: FakeEvolution;
  let branchId: string;
  let otherBranchId: string;
  let instance: string;
  const logged: string[] = [];
  const sessions = new Map<string, string>();
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const previous = { ...process.env };
  const call = (method: 'get' | 'post' | 'put' | 'delete', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const overview = async () => (await call('get', '/admin/whatsapp').expect(200)).body as Json;
  const branch = async (id = branchId) => ((await overview()).branches as Json[]).find((row) => row.branch_id === id) as Json;
  const messages = async () => (await call('get', '/admin/whatsapp/messages').expect(200)).body as Json[];
  const webhook = (body: Json, token = webhookToken(CONFIG.apiKey, String(body.instance))) =>
    request(app.getHttpServer()).post('/integrations/whatsapp/webhook').set('X-Forwarded-For', ip).set(WEBHOOK_HEADER, token).send(body);
  // Relógio do teste: 10h de Brasília, avançando a cada rodada mais que o intervalo entre mensagens.
  let clock = Date.parse('2031-03-10T10:00:00-03:00');
  const tick = () => service.tick(new Date((clock += 60_000)));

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
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
  });

  afterAll(async () => {
    await app.close();
    process.env = previous;
  });

  it('sem o serviço configurado a tela abre e avisa; ligar o número recusa', async () => {
    service.useEvolution(null);
    const board = await overview();
    expect(board.configured).toBe(false);
    expect((board.branches as Json[]).length).toBeGreaterThanOrEqual(2);
    [branchId, otherBranchId] = (board.branches as Json[]).map((row) => row.branch_id as string);
    instance = `suri-${branchId.replaceAll('-', '')}`;
    expect(await branch()).toMatchObject({ configured: false, status: 'disconnected', hourly_limit: 30, daily_limit: 200 });
    expect(codeOf(await call('post', `/admin/whatsapp/${branchId}/connect`).expect(409))).toBe('FA364');
    expect(await service.tick()).toEqual({ sent: 0, failed: 0 });
    service.useEvolution(CONFIG, evolution.fetcher);
    expect((await overview()).configured).toBe(true);
  });

  it('só quem tem a permissão administra o WhatsApp', async () => {
    expect(codeOf(await call('get', '/admin/whatsapp', OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/admin/whatsapp/messages', OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', `/admin/whatsapp/${branchId}/connect`, OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', `/admin/whatsapp/${branchId}/messages`, OPERATOR).send({ phone: '41999990000', text: 'Oi' }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', '/admin/whatsapp/nao-e-id/connect').expect(422))).toBe('FA005');
    await request(app.getHttpServer()).get('/admin/whatsapp').set('X-Forwarded-For', ip).expect(401);
    expect(evolution.instances.size).toBe(0);
  });

  it('ligar: cria a conexão, mostra o QR Code e, lido o código, fica conectado com o número', async () => {
    const first = (await call('post', `/admin/whatsapp/${branchId}/connect`).expect(200)).body as Json;
    expect(first).toEqual({ status: 'connecting', qrCode: 'data:image/png;base64,QUJD', pairingCode: null });
    expect(evolution.instances.get(instance)?.webhook).toMatchObject({
      enabled: true, url: 'http://api.test:3000/integrations/whatsapp/webhook', headers: { [WEBHOOK_HEADER]: webhookToken(CONFIG.apiKey, instance) },
    });
    expect(await branch()).toMatchObject({ configured: true, status: 'connecting', phone: null });
    // A tela pergunta de novo: QR Code novo.
    expect(((await call('post', `/admin/whatsapp/${branchId}/connect`).expect(200)).body as Json).qrCode).toBe('data:image/png;base64,REVG');
    // O celular leu o código: o serviço avisa.
    evolution.instances.get(instance)!.state = 'open';
    await webhook({ event: 'connection.update', instance, data: { instance, state: 'open', statusReason: 200, wuid: '554130001000@s.whatsapp.net' } }).expect(200);
    expect(await branch()).toMatchObject({ status: 'connected', phone: '554130001000' });
    expect((await call('post', `/admin/whatsapp/${branchId}/connect`).expect(200)).body).toEqual({ status: 'connected', qrCode: null, pairingCode: null });
  });

  it('aviso sem o valor da conexão é recusado e não muda nada', async () => {
    const body = { event: 'connection.update', instance, data: { instance, state: 'close' } };
    expect(codeOf(await webhook(body, 'a'.repeat(64)).expect(403))).toBe('FA002');
    expect(codeOf(await webhook(body, webhookToken(CONFIG.apiKey, `suri-${otherBranchId.replaceAll('-', '')}`)).expect(403))).toBe('FA002');
    expect(codeOf(await webhook({ ...body, instance: 'outra' }).expect(403))).toBe('FA002');
    await request(app.getHttpServer()).post('/integrations/whatsapp/webhook').set('X-Forwarded-For', ip).send(body).expect(403);
    expect((await branch()).status).toBe('connected');
    // Evento que não interessa é aceito e ignorado.
    await webhook({ event: 'qrcode.updated', instance, data: {} }).expect(200);
  });

  it('envio de teste: entra na fila, sai na rodada, e o serviço avisa entregue e lida', async () => {
    expect(codeOf(await call('post', `/admin/whatsapp/${branchId}/messages`).send({ phone: '123', text: 'Oi' }).expect(422))).toBe('FA367');
    expect(codeOf(await call('post', `/admin/whatsapp/${branchId}/messages`).send({ phone: '41999990000', text: '  ' }).expect(422))).toBe('FA368');
    expect(codeOf(await call('post', `/admin/whatsapp/${otherBranchId}/messages`).send({ phone: '41999990000', text: 'Oi' }).expect(422))).toBe('FA365');
    const { id } = (await call('post', `/admin/whatsapp/${branchId}/messages`).send({ phone: '(41) 99999-0000', name: 'Maria', text: 'Olá, teste do Suri.' }).expect(201)).body as Json;
    expect((await messages()).find((m) => m.id === id)).toMatchObject({ status: 'pending', to_phone: '5541*****0000', to_name: 'MARIA', kind: 'test' });
    expect(await tick()).toEqual({ sent: 1, failed: 0 });
    expect(evolution.sent).toEqual([{ instance, number: '5541999990000', text: 'Olá, teste do Suri.' }]);
    expect((await messages()).find((m) => m.id === id)).toMatchObject({ status: 'sent', attempts: 1 });
    expect(await branch()).toMatchObject({ sent_hour: 1, sent_today: 1, pending: 0 });
    // Nada na fila: a rodada não envia.
    expect(await tick()).toEqual({ sent: 0, failed: 0 });

    const update = (status: string) => webhook({ event: 'messages.update', instance, data: { keyId: 'MSG1', remoteJid: '5541999990000@s.whatsapp.net', fromMe: true, status } }).expect(200);
    await update('SERVER_ACK');
    expect((await messages()).find((m) => m.id === id)?.status).toBe('sent');
    await update('DELIVERY_ACK');
    expect((await messages()).find((m) => m.id === id)).toMatchObject({ status: 'delivered' });
    await update('READ');
    expect((await messages()).find((m) => m.id === id)).toMatchObject({ status: 'read' });
    // Aviso atrasado não volta a situação.
    await update('DELIVERY_ACK');
    expect((await messages()).find((m) => m.id === id)?.status).toBe('read');
  });

  it('uma mensagem por número a cada rodada; número sem WhatsApp falha sem tentar de novo', async () => {
    const send = async (phone: string) => ((await call('post', `/admin/whatsapp/${branchId}/messages`).send({ phone, text: 'Aviso' }).expect(201)).body as Json).id as string;
    const first = await send('41988880001');
    const second = await send('41988880002');
    evolution.nextSend = 'no_whatsapp';
    expect(await tick()).toEqual({ sent: 0, failed: 1 });
    expect((await messages()).find((m) => m.id === first)).toMatchObject({ status: 'failed' });
    expect((await messages()).find((m) => m.id === second)?.status).toBe('pending');
    expect(await tick()).toEqual({ sent: 1, failed: 0 });
    expect((await messages()).find((m) => m.id === second)?.status).toBe('sent');
  });

  it('falha passageira tenta de novo mais tarde; mensagem na fila pode ser cancelada', async () => {
    const { id } = (await call('post', `/admin/whatsapp/${branchId}/messages`).send({ phone: '41988880003', text: 'Aviso' }).expect(201)).body as Json;
    evolution.nextSend = 'error';
    expect(await tick()).toEqual({ sent: 0, failed: 1 });
    expect((await messages()).find((m) => m.id === id)).toMatchObject({ status: 'pending', attempts: 1, last_error: 'HTTP 500' });
    // Antes da hora da nova tentativa, nada sai.
    expect(await tick()).toEqual({ sent: 0, failed: 0 });
    await call('post', `/admin/whatsapp/messages/${id}/cancel`).expect(200);
    expect((await messages()).find((m) => m.id === id)?.status).toBe('canceled');
    expect(codeOf(await call('post', `/admin/whatsapp/messages/${id}/cancel`).expect(422))).toBe('FA371');
  });

  it('quem pediu para não receber fica fora da fila', async () => {
    const { id } = (await call('post', '/admin/whatsapp/blocked').send({ phone: '(41) 97777-0000', reason: 'Pediu no balcão' }).expect(201)).body as Json;
    expect(((await overview()).blocked as Json[]).find((row) => row.id === id)).toMatchObject({ reason: 'PEDIU NO BALCÃO' });
    expect(codeOf(await call('post', `/admin/whatsapp/${branchId}/messages`).send({ phone: '41977770000', text: 'Oi' }).expect(422))).toBe('FA366');
    await call('delete', `/admin/whatsapp/blocked/${id}`).expect(200);
    const sent = (await call('post', `/admin/whatsapp/${branchId}/messages`).send({ phone: '41977770000', text: 'Oi' }).expect(201)).body as Json;
    await call('post', `/admin/whatsapp/messages/${sent.id}/cancel`).expect(200);
  });

  it('limites da filial: grava os válidos e recusa os fora da faixa', async () => {
    const limits = { hourlyLimit: 20, dailyLimit: 100, intervalSeconds: 45, windowStart: '09:00', windowEnd: '18:00' };
    await call('put', `/admin/whatsapp/${branchId}`).send(limits).expect(200);
    expect(await branch()).toMatchObject({ hourly_limit: 20, daily_limit: 100, interval_seconds: 45, window_start: '09:00', window_end: '18:00' });
    expect(codeOf(await call('put', `/admin/whatsapp/${branchId}`).send({ ...limits, hourlyLimit: 500 }).expect(422))).toBe('FA369');
  });

  it('mensagens automáticas: a filial liga cada tipo, ajusta o texto e os dias; a rotina diária roda', async () => {
    const list = (await call('get', `/admin/whatsapp/${branchId}/notices`).expect(200)).body as Json[];
    expect(list.map((n) => [n.kind, n.enabled, n.days])).toEqual([['sale_invoice', false, []], ['credit_due', false, [3]], ['credit_overdue', false, [1, 7]]]);
    await call('put', `/admin/whatsapp/${branchId}/notices/credit_due`).send({ enabled: true, template: 'Oi {cliente}, vence {vencimento}.', days: [5, 1] }).expect(200);
    const saved = ((await call('get', `/admin/whatsapp/${branchId}/notices`).expect(200)).body as Json[])[1];
    expect(saved).toMatchObject({ enabled: true, template: 'Oi {cliente}, vence {vencimento}.', days: [1, 5] });
    expect(codeOf(await call('put', `/admin/whatsapp/${branchId}/notices/credit_due`).send({ enabled: true, days: [45] }).expect(422))).toBe('FA376');
    expect(codeOf(await call('put', `/admin/whatsapp/${branchId}/notices/outro`).send({ enabled: true }).expect(422))).toBe('FA005');
    expect(codeOf(await call('put', `/admin/whatsapp/${branchId}/notices/sale_invoice`).send({ enabled: true, template: 'x'.repeat(1001) }).expect(422))).toBe('FA368');
    expect(codeOf(await call('get', `/admin/whatsapp/${branchId}/notices`, OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('put', `/admin/whatsapp/${branchId}/notices/sale_invoice`, OPERATOR).send({ enabled: true }).expect(403))).toBe('FA002');
    // Ninguém com crediário vencendo nesses dias no banco de teste: a rotina confere e não põe nada na fila.
    expect(await service.creditNotices()).toMatchObject({ changed: 0 });
  });

  it('mensagem avulsa pelo cadastro: uma pessoa, pelo telefone do cadastro; cliente só com autorização', async () => {
    const digit = (digits: number[]) => {
      const rest = (digits.reduce((sum, d, i) => sum + d * (digits.length + 1 - i), 0) * 10) % 11;
      return rest === 10 ? 0 : rest;
    };
    const base = Array.from({ length: 9 }, (_, i) => (i === 0 ? randomInt(1, 9) : randomInt(10)));
    if (new Set(base).size === 1) base[1] = (base[1] + 1) % 10;
    const cpf = [...base, digit(base), digit([...base, digit(base)])].join('');
    const customerId = ((await call('post', '/admin/customers').send({ personType: 'individual', document: cpf, name: 'Joana Avulsa', phone: '41966660001' }).expect(201)).body as Json).id as string;
    const path = `/admin/whatsapp/recipients/customer/${customerId}`;
    expect((await call('get', path).expect(200)).body).toMatchObject({ can_send: true, phone: '5541*****0001', consent: false, blocked: false, recent: [] });
    expect((((await call('get', path).expect(200)).body as Json).branches as Json[]).find((row) => row.branch_id === branchId)).toMatchObject({ connected: true });
    expect(codeOf(await call('post', `${path}/messages`).send({ branchId, text: 'Olá, Joana.' }).expect(422))).toBe('FA378');
    await call('post', `/admin/customers/${customerId}/consents`).send({ purpose: 'whatsapp', granted: true, channel: 'store' }).expect(201);
    expect(codeOf(await call('post', `${path}/messages`).send({ branchId, text: '' }).expect(422))).toBe('FA368');
    expect(codeOf(await call('post', `${path}/messages`).send({ text: 'Olá.' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', `${path}/messages`).send({ branchId: otherBranchId, text: 'Olá.' }).expect(422))).toBe('FA365');
    expect(codeOf(await call('post', `/admin/whatsapp/recipients/outro/${customerId}/messages`).send({ branchId, text: 'Olá.' }).expect(422))).toBe('FA005');
    const { id } = (await call('post', `${path}/messages`).send({ branchId, text: 'Olá, Joana. Seu pedido chegou.' }).expect(201)).body as Json;
    expect(codeOf(await call('post', `${path}/messages`).send({ branchId, text: 'De novo.' }).expect(409))).toBe('FA379');
    expect((await messages()).find((m) => m.id === id)).toMatchObject({ status: 'pending', kind: 'manual', to_phone: '5541*****0001', to_name: 'JOANA AVULSA' });
    expect(((await call('get', path).expect(200)).body as Json).recent[0]).toMatchObject({ id, status: 'pending', body: 'Olá, Joana. Seu pedido chegou.' });
    // O relógio deste teste está anos à frente: a rodada trata a mensagem como vencida (48 horas) e não envia.
    expect(await tick()).toEqual({ sent: 0, failed: 0 });
    expect((await messages()).find((m) => m.id === id)).toMatchObject({ status: 'canceled', last_error: 'Passou do prazo de envio' });
    // Sem a permissão de enviar: a tela só sabe que não pode, e o envio recusa.
    expect((await call('get', path, OPERATOR).expect(200)).body).toEqual({ can_send: false });
    expect(codeOf(await call('post', `${path}/messages`, OPERATOR).send({ branchId, text: 'Olá.' }).expect(403))).toBe('FA002');
  });

  it('conexão caída no envio: a mensagem espera e a filial aparece desconectada; desligar pela tela', async () => {
    const { id } = (await call('post', `/admin/whatsapp/${branchId}/messages`).send({ phone: '41988880004', text: 'Aviso' }).expect(201)).body as Json;
    evolution.nextSend = 'closed';
    expect(await tick()).toEqual({ sent: 0, failed: 1 });
    expect((await messages()).find((m) => m.id === id)).toMatchObject({ status: 'pending', attempts: 0 });
    expect((await branch()).status).toBe('disconnected');
    expect(await tick()).toEqual({ sent: 0, failed: 0 });
    // Volta pelo aviso do serviço e a mensagem sai.
    await webhook({ event: 'CONNECTION_UPDATE', instance, data: { instance, state: 'open' } }).expect(200);
    expect(await branch()).toMatchObject({ status: 'connected', phone: '554130001000' });
    expect(await tick()).toEqual({ sent: 1, failed: 0 });
    await call('post', `/admin/whatsapp/${branchId}/disconnect`).expect(200);
    expect(evolution.instances.get(instance)?.state).toBe('close');
    expect((await branch()).status).toBe('disconnected');
  });

  it('serviço fora do ar: a tela recebe o erro próprio', async () => {
    evolution.down = true;
    expect(codeOf(await call('post', `/admin/whatsapp/${branchId}/connect`).expect(502))).toBe('FA370');
    evolution.down = false;
  });

  it('o telefone e o texto das mensagens nunca vão para o log', () => {
    const all = logged.join('\n');
    for (const secret of ['41999990000', '41988880001', '41988880003', '41977770000', '41966660001', '554130001000', 'Olá, teste do Suri', 'Seu pedido chegou', CONFIG.apiKey]) expect(all).not.toContain(secret);
    expect(all).toContain('conexão do WhatsApp mudou');
  });
});
