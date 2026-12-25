// Plataforma contra o banco real: empresa nova como cliente separado, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomBytes, randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { codeFromDbError } from '@farmaerp/error-catalog';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from './../src/database.service.js';
import { runWithContext } from './../src/observability/request-context.js';
import { AppModule } from './../src/app.module.js';
import {
  AppLogger,
  createPinoLogger,
} from './../src/observability/app-logger.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

// CNPJ de teste, gerado ao acaso.
function cnpj(): string {
  const base = Array.from({ length: 12 }, () => randomInt(10));
  if (new Set(base).size === 1) base[0] = (base[0] + 1) % 10;
  const digit = (digits: number[]) => {
    const weights = digits.length === 12 ? [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2] : [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2];
    const rest = digits.reduce((sum, d, i) => sum + d * weights[i], 0) % 11;
    return rest < 2 ? 0 : 11 - rest;
  };
  const first = digit(base);
  return [...base, first, digit([...base, first])].join('');
}

describe('plataforma contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const login = async (email: string, password: string) =>
    (await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', newIp()).send({ email, password }).expect(200)).body as Json;
  const call = (method: 'get' | 'post', path: string, token: string) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', newIp()).set('Authorization', `Bearer ${token}`);

  beforeAll(async () => {
    const destination = new Writable({
      write(_chunk: Buffer, _encoding, callback) {
        callback();
      },
    });
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger)
      .useValue(new AppLogger(createPinoLogger(destination)))
      .compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, MANAGER]) sessions.set(email, (await login(email, PASSWORD)).token as string);
  });

  afterAll(async () => {
    await app.close();
  });

  it('só o administrador da plataforma vê e cadastra; a empresa nova não vê nada da rede de demonstração', async () => {
    expect((await call('get', '/auth/me', sessions.get(ADMIN)!).expect(200)).body).toMatchObject({ platformAdmin: true });
    expect((await call('get', '/auth/me', sessions.get(MANAGER)!).expect(200)).body).toMatchObject({ platformAdmin: false });
    expect((await call('get', '/platform/tenants', sessions.get(MANAGER)!).expect(403)).body).toMatchObject({ code: 'FA002' });

    const email = `dona-${randomBytes(4).toString('hex')}@farmacia.test`;
    const body = {
      groupName: `Farmácia Nova ${randomBytes(3).toString('hex')}`, cnpj: cnpj(), legalName: 'Farmácia Nova Ltda', tradeName: 'Farmácia Nova',
      branch: { name: 'Matriz', state: 'SP', city: 'Campinas' },
      admin: { name: 'Dona da Farmácia', email },
    };
    expect((await call('post', '/platform/tenants', sessions.get(MANAGER)!).send(body).expect(403)).body).toMatchObject({ code: 'FA002' });
    expect((await call('post', '/platform/tenants', sessions.get(ADMIN)!).send({ ...body, cnpj: undefined }).expect(422)).body)
      .toMatchObject({ code: 'FA005' });
    const created = (await call('post', '/platform/tenants', sessions.get(ADMIN)!).send(body).expect(201)).body as Json;
    expect(created).toMatchObject({ groupId: expect.any(String), branchId: expect.any(String), temporaryPassword: expect.any(String) });
    expect((await call('post', '/platform/tenants', sessions.get(ADMIN)!).send(body).expect(409)).body).toMatchObject({ code: 'FA213' });
    const tenants = (await call('get', '/platform/tenants', sessions.get(ADMIN)!).expect(200)).body as Json[];
    expect(tenants.find((t) => t.group_id === created.groupId)).toMatchObject({ name: body.groupName.toUpperCase(), branch_count: 1, user_count: 1, admin_email: email });

    // O administrador novo entra com a senha temporária, troca e só vê o que é dele.
    const first = await login(email, created.temporaryPassword as string);
    expect(first.mustChangePassword).toBe(true);
    await call('post', '/auth/change-password', first.token as string)
      .send({ currentPassword: created.temporaryPassword, newPassword: 'senha-nova-da-farmacia' })
      .expect(200);
    const token = (await login(email, 'senha-nova-da-farmacia')).token as string;
    expect((await call('get', '/auth/me', token).expect(200)).body).toMatchObject({ platformAdmin: false });
    expect((await call('get', '/platform/tenants', token).expect(403)).body).toMatchObject({ code: 'FA002' });
    const structure = (await call('get', '/admin/structure', token).expect(200)).body as Json;
    expect((structure.branches as Json[]).map((b) => b.id)).toEqual([created.branchId]);
    expect((await call('get', '/admin/customers', token).expect(200)).body).toMatchObject([]);
    expect(((await call('get', '/admin/users', token).expect(200)).body as Json[]).map((u) => u.email)).toEqual([email]);
    expect((await call('get', '/admin/terminals', token).expect(200)).body).toEqual([]);
  });

  it('o administrador da plataforma entra no cliente só para ver', async () => {
    const admin = (await login(ADMIN, PASSWORD)).token as string;
    const email = `dono-${randomBytes(4).toString('hex')}@farmacia.test`;
    const created = (await call('post', '/platform/tenants', admin).send({
      groupName: `Farmácia Vista ${randomBytes(3).toString('hex')}`, cnpj: cnpj(), legalName: 'Farmácia Vista Ltda', tradeName: 'Farmácia Vista',
      branch: { name: 'Matriz', state: 'SP', city: 'Campinas' }, admin: { name: 'Dono', email },
    }).expect(201)).body as Json;
    const own = (await call('get', '/auth/me', admin).expect(200)).body as Json;
    await call('post', `/platform/access/${created.groupId}`, sessions.get(MANAGER)!).expect(403);
    await call('post', `/platform/access/${created.groupId}`, admin).expect(200);

    const me = (await call('get', '/auth/me', admin).expect(200)).body as Json;
    expect(me).toMatchObject({ userId: created.adminId, name: own.name, platformAdmin: false, viewing: { groupName: expect.stringContaining('VISTA') } });
    // As telas mostram só o cliente; a Plataforma fica fora até sair.
    expect(((await call('get', '/admin/structure', admin).expect(200)).body.branches as Json[]).map((b) => b.id)).toEqual([created.branchId]);
    expect(((await call('get', '/admin/users', admin).expect(200)).body as Json[]).map((u) => u.email)).toEqual([email]);
    expect((await call('get', '/admin/platform-access', admin).expect(200)).body).toMatchObject([{ user_name: own.name, ended_at: null }]);
    await call('get', '/platform/tenants', admin).expect(403);

    // Nada muda: nem pelas rotas de alteração, nem pela troca de senha.
    const write = await call('post', '/admin/customers', admin).send({ name: 'Cliente' }).expect(403);
    expect(write.body).toMatchObject({ code: 'FA523' });
    expect((await call('post', '/auth/change-password', admin).send({ currentPassword: 'x', newPassword: 'y' }).expect(403)).body).toMatchObject({ code: 'FA523' });
    for (const path of [`fiscal-documents/${uuidv7()}/resend`, `sales/${uuidv7()}/nfce-resend`, 'sales/nfce-resend']) {
      expect((await call('post', `/admin/${path}`, admin).send({}).expect(403)).body, path).toMatchObject({ code: 'FA523' });
    }
    // Uma rota de leitura que gravasse também não passaria: o próprio banco recusa.
    const database = app.get(DatabaseService);
    const attempt = runWithContext({ traceId: uuidv7(), userId: created.adminId as string, readOnly: true }, () =>
      database.withContext((db) => db.query('UPDATE branch SET name = name')));
    await expect(attempt).rejects.toSatisfy((error) => codeFromDbError(error) === 'FA523');
    const inside = runWithContext({ traceId: uuidv7(), userId: created.adminId as string, readOnly: true }, () =>
      database.withContext(async (db) => {
        await db.query('SELECT 1');
        return db.query('SET TRANSACTION READ WRITE');
      }));
    await expect(inside).rejects.toThrow();

    await call('post', '/platform/access/leave', admin).expect(200);
    expect((await call('get', '/auth/me', admin).expect(200)).body).toEqual(own);
    await call('get', '/platform/tenants', admin).expect(200);
    // Para alterar: com motivo, muda de verdade, menos notas e a senha do administrador.
    expect((await call('post', `/platform/access/${created.groupId}`, admin).send({ change: true }).expect(422)).body).toMatchObject({ code: 'FA526' });
    await call('post', `/platform/access/${created.groupId}`, admin).send({ change: true, reason: 'Configuração inicial' }).expect(200);
    const acting = (await call('get', '/auth/me', admin).expect(200)).body as Json;
    expect(acting).toMatchObject({ platformAdmin: false, viewing: { canChange: true } });
    await call('post', '/admin/users', admin).send({ name: 'BALCONISTA' }).expect(201);
    // As telas que a plataforma abre dentro do cliente não contam como uso dele.
    await call('post', '/screen-usage', admin).send({ screen: '/vendas' }).expect(204);
    // O usuário da plataforma não aparece na lista do cliente.
    expect(((await call('get', '/admin/users', admin).expect(200)).body as Json[]).map((u) => u.name).sort()).toEqual(['BALCONISTA', 'DONO']);
    const blocked = async (path: string) => (await call('post', path, admin).send({}).expect(403)).body.code as string;
    for (const path of ['purchase-returns/x/nfe', 'stock-transfers/x/nfe', 'central-nfe/x/cancel', 'fiscal-documents/voids', 'fiscal-documents/x/consult',
      'fiscal-documents/x/cancel', 'fiscal-documents/x/dismiss', 'nfe-corrections/sale/x', 'purchase-summaries/x/awareness',
      'purchase-key-requests']) {
      expect(await blocked(`/admin/${path}`), path).toBe('FA529');
    }
    // O reenvio da nota passa, só dentro deste cliente: a nota e a venda de fora não existem para ela.
    const outside = uuidv7();
    expect((await call('post', `/admin/fiscal-documents/${outside}/resend`, admin).expect(404)).body).toMatchObject({ code: 'FA006' });
    expect((await call('post', `/admin/sales/${outside}/nfce-resend`, admin).expect(404)).body).toMatchObject({ code: 'FA006' });
    expect((await call('post', '/admin/sales/nfce-resend', admin).send({ saleIds: [outside] }).expect(200)).body)
      .toEqual({ results: [{ sale_id: outside, sale_code: null, error_code: 'FA006' }] });
    expect((await call('post', `/admin/users/${created.adminId}/temporary-password`, admin).expect(403)).body).toMatchObject({ code: 'FA528' });
    await call('post', '/platform/access/leave', admin).expect(200);
    const today = new Date().toLocaleDateString('en-CA', { timeZone: 'America/Sao_Paulo' });
    const usage = (await call('get', `/platform/screen-usage?from=${today}&to=${today}`, admin).expect(200)).body as Json;
    expect((usage.clients as Json[]).find((c) => c.group_id === created.groupId)).toMatchObject({ opened: 0, people: 0 });

    // Senha temporária nova do administrador do cliente.
    await call('post', `/platform/access/${created.groupId}/password`, sessions.get(MANAGER)!).expect(403);
    const reset = (await call('post', `/platform/access/${created.groupId}/password`, admin).expect(200)).body as Json;
    expect(reset).toEqual({ email, temporaryPassword: expect.any(String) });
    expect((await login(email, reset.temporaryPassword as string)).mustChangePassword).toBe(true);
    // Sair da conta funciona mesmo vendo um cliente.
    await call('post', `/platform/access/${created.groupId}`, admin).expect(200);
    await call('post', '/auth/logout', admin).expect(200);
    await call('get', '/auth/me', admin).expect(401);
  });
});
