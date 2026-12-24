// Curva ABC de produtos contra o banco real: parâmetros, expediente, feriados, exceção por
// subcategoria, recálculo, listas e a rotina.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { AbcService } from './../src/customers/abc.service.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const BRANCH_CENTRO = '019a0000-0000-7000-8000-000000000005';
const SUBCATEGORY = '019a0000-0000-7000-8000-000000000022';
const CATEGORY = '019a0000-0000-7000-8000-000000000021';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('curva ABC de produtos contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const previous = { ...process.env };
  const call = (method: 'get' | 'post' | 'put' | 'delete', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const DATA = { periodDays: 120, aMin: 10, bMin: 5, cMin: 2, dMin: 0.01, aIntervalDays: 7, bIntervalDays: 5, cIntervalDays: 3, dIntervalDays: 2 };
  const OPEN = { sunday: 'full', monday: 'full', tuesday: 'full', wednesday: 'full', thursday: 'full', friday: 'full', saturday: 'full', holiday: 'full' };

  beforeAll(async () => {
    process.env.ABC_WORKER = 'off';
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger).useValue(new AppLogger(createPinoLogger(new Writable({ write: (_c, _e, cb) => cb() })))).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, OPERATOR]) {
      sessions.set(email, ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
  });

  afterAll(async () => {
    await call('put', `/admin/product-abc/settings/${BRANCH_CENTRO}`).send(DATA);
    await call('put', `/admin/product-abc/calendar/${BRANCH_CENTRO}`).send(OPEN);
    await app.close();
    process.env = previous;
  });

  it('parâmetros: quem configura troca; valores errados e quem não pode são recusados', async () => {
    const before = ((await call('get', '/admin/product-abc/settings').expect(200)).body as Json[]).find((row) => row.branch_id === BRANCH_CENTRO);
    expect(before).toMatchObject({ branch_name: 'LOJA CENTRO', can_manage: true });
    expect(codeOf(await call('put', `/admin/product-abc/settings/${BRANCH_CENTRO}`).send({ ...DATA, aMin: '10' }).expect(422))).toBe('FA584');
    expect(codeOf(await call('put', `/admin/product-abc/settings/${BRANCH_CENTRO}`).send({ ...DATA, bMin: 20 }).expect(422))).toBe('FA584');
    expect(codeOf(await call('put', `/admin/product-abc/settings/${BRANCH_CENTRO}`).send({ ...DATA, periodDays: 3 }).expect(422))).toBe('FA584');
    expect(codeOf(await call('put', `/admin/product-abc/settings/${BRANCH_CENTRO}`, OPERATOR).send(DATA).expect(403))).toBe('FA002');
    await call('put', `/admin/product-abc/settings/${BRANCH_CENTRO}`).send({ ...DATA, periodDays: 180, cMin: 2.5 }).expect(200);
    const after = ((await call('get', '/admin/product-abc/settings').expect(200)).body as Json[]).find((row) => row.branch_id === BRANCH_CENTRO);
    expect(after).toMatchObject({ period_days: 180, a_min: '10.00', c_min: '2.50', d_interval_days: 2 });
  });

  it('expediente e feriados mudam os dias úteis do período', async () => {
    const days = async () => Number(((await call('get', '/admin/product-abc/settings').expect(200)).body as Json[]).find((row) => row.branch_id === BRANCH_CENTRO)!.working_days);
    await call('put', `/admin/product-abc/calendar/${BRANCH_CENTRO}`).send(OPEN).expect(200);
    expect(await days()).toBe(180);
    expect(codeOf(await call('put', `/admin/product-abc/calendar/${BRANCH_CENTRO}`).send({ ...OPEN, sunday: 'never' }).expect(422))).toBe('FA585');
    expect(codeOf(await call('put', `/admin/product-abc/calendar/${BRANCH_CENTRO}`, OPERATOR).send(OPEN).expect(403))).toBe('FA002');
    await call('put', `/admin/product-abc/calendar/${BRANCH_CENTRO}`).send({ ...OPEN, sunday: 'closed', saturday: 'half' }).expect(200);
    expect(await days()).toBeLessThan(150);

    const year = new Date().getFullYear();
    const listed = (await call('get', `/admin/product-abc/holidays?year=${year}`).expect(200)).body as Json[];
    expect(listed.filter((row) => row.is_national).map((row) => row.holiday_on)).toContain(`${year}-12-25`);
    expect(codeOf(await call('get', '/admin/product-abc/holidays').expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/product-abc/holidays').send({ branchId: BRANCH_CENTRO, day: `${year}-12-25`, name: 'Natal' }).expect(409))).toBe('FA586');
    expect(codeOf(await call('post', '/admin/product-abc/holidays').send({ branchId: BRANCH_CENTRO, day: '25/12/2026', name: 'Natal' }).expect(422))).toBe('FA585');
    expect(codeOf(await call('post', '/admin/product-abc/holidays', OPERATOR).send({ branchId: BRANCH_CENTRO, day: `${year}-08-11`, name: 'Teste' }).expect(403))).toBe('FA002');
    // Dia sorteado para o teste poder rodar de novo no mesmo banco (a exclusão é lógica, o dia fica livre).
    const day = `${year + 1}-0${1 + randomInt(9)}-${10 + randomInt(9)}`;
    const existing = ((await call('get', `/admin/product-abc/holidays?year=${year + 1}`).expect(200)).body as Json[]).find((row) => row.holiday_on === day);
    if (existing?.id) await call('delete', `/admin/product-abc/holidays/${existing.id as string}`).expect(200);
    if (!existing?.is_national) {
      const created = (await call('post', '/admin/product-abc/holidays').send({ branchId: BRANCH_CENTRO, day, name: ' Aniversário da cidade ' }).expect(200)).body as Json;
      const mine = ((await call('get', `/admin/product-abc/holidays?year=${year + 1}`).expect(200)).body as Json[]).find((row) => row.id === created.id);
      expect(mine).toMatchObject({ holiday_on: day, name: 'ANIVERSÁRIO DA CIDADE', branch_id: BRANCH_CENTRO, is_national: false, can_manage: true });
      expect(codeOf(await call('delete', `/admin/product-abc/holidays/${created.id as string}`, OPERATOR).expect(403))).toBe('FA002');
      await call('delete', `/admin/product-abc/holidays/${created.id as string}`).expect(200);
    }
  });

  it('exceção por subcategoria: grava, lista e tira; categoria do meio é recusada', async () => {
    const rule = { aMin: 30, bMin: 20, cMin: 10, dMin: 1 };
    expect(codeOf(await call('put', `/admin/product-abc/category-rules/${BRANCH_CENTRO}/${CATEGORY}`).send(rule).expect(422))).toBe('FA587');
    expect(codeOf(await call('put', `/admin/product-abc/category-rules/${BRANCH_CENTRO}/${SUBCATEGORY}`).send({ ...rule, dMin: 10 }).expect(422))).toBe('FA584');
    expect(codeOf(await call('put', `/admin/product-abc/category-rules/${BRANCH_CENTRO}/${SUBCATEGORY}`, OPERATOR).send(rule).expect(403))).toBe('FA002');
    await call('put', `/admin/product-abc/category-rules/${BRANCH_CENTRO}/${SUBCATEGORY}`).send(rule).expect(200);
    const find = async () => ((await call('get', `/admin/product-abc/category-rules?branch=${BRANCH_CENTRO}`).expect(200)).body as Json[]).find((row) => row.category_id === SUBCATEGORY);
    expect(await find()).toMatchObject({ a_min: '30.00', d_min: '1.00' });
    await call('delete', `/admin/product-abc/category-rules/${BRANCH_CENTRO}/${SUBCATEGORY}`).expect(200);
    expect(await find()).toMatchObject({ a_min: null });
  });

  it('calculadora: simula com parâmetros de teste sem gravar; valores errados e quem não pode são recusados', async () => {
    const path = `/admin/product-abc/simulate/${BRANCH_CENTRO}`;
    const TRY = { periodDays: 30, aMin: 10, bMin: 5, cMin: 2, dMin: 0.01 };
    const before = ((await call('get', '/admin/product-abc/settings').expect(200)).body as Json[]).find((row) => row.branch_id === BRANCH_CENTRO);
    const result = (await call('post', path).send({ ...TRY, calendar: { ...OPEN, sunday: 'closed' }, onlyChanged: false, search: '' }).expect(200)).body as Json;
    expect(result).toMatchObject({ periodDays: 30, mins: { aMin: 10, dMin: 0.01 }, total: expect.any(Number), changed: expect.any(Number) });
    expect((result.fullDays as number) + (result.halfDays as number) + (result.closedDays as number)).toBe(30);
    expect(result.closedDays as number).toBeGreaterThanOrEqual(4);
    expect(Array.isArray(result.products)).toBe(true);
    const counts = result.simulated as Record<string, number>;
    expect(counts.A + counts.B + counts.C + counts.D + counts.none).toBe(result.total);
    const changed = (await call('post', path).send({ ...TRY, onlyChanged: true }).expect(200)).body as Json;
    expect((changed.products as Json[]).every((row) => row.currentCurve !== row.simulatedCurve)).toBe(true);
    expect(codeOf(await call('post', path).send({ ...TRY, periodDays: 3 }).expect(422))).toBe('FA584');
    expect(codeOf(await call('post', path).send({ ...TRY, bMin: 20 }).expect(422))).toBe('FA584');
    expect(codeOf(await call('post', path).send({ ...TRY, endOn: '07/12/2026' }).expect(422))).toBe('FA584');
    expect(codeOf(await call('post', path).send({ ...TRY, endOn: '2999-01-01' }).expect(422))).toBe('FA584');
    expect(codeOf(await call('post', path).send({ ...TRY, calendar: { ...OPEN, monday: 'x' } }).expect(422))).toBe('FA584');
    expect(codeOf(await call('post', path).send({ ...TRY, onlyChanged: 'sim' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/product-abc/simulate/nada').send(TRY).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', path, OPERATOR).send(TRY).expect(403))).toBe('FA002');
    const after = ((await call('get', '/admin/product-abc/settings').expect(200)).body as Json[]).find((row) => row.branch_id === BRANCH_CENTRO);
    expect(after).toEqual(before);
  });

  it('calculadora, média mensal: simula com o corte das vendas atípicas; valores errados e quem não pode são recusados', async () => {
    const path = `/admin/product-abc/average/${BRANCH_CENTRO}`;
    const TRY = { periodDays: 60, calendar: OPEN };
    const result = (await call('post', path).send({ ...TRY, sensitivity: 4, floor: 20, minSales: 6, onlyAffected: false, search: '' }).expect(200)).body as Json;
    expect(result).toMatchObject({ periodDays: 60, workingDays: 60, cut: { sensitivity: 4, floor: 20, minSales: 6 }, total: expect.any(Number), withAtypical: expect.any(Number), withZeroDays: expect.any(Number) });
    expect(Array.isArray(result.products)).toBe(true);
    const defaults = (await call('post', path).send(TRY).expect(200)).body as Json;
    expect(defaults.cut).toEqual({ sensitivity: 3, floor: 10, minSales: 5 });
    const affected = (await call('post', path).send({ ...TRY, onlyAffected: true }).expect(200)).body as Json;
    expect((affected.products as Json[]).every((row) => (row.atypicalSales as number) > 0 || (row.zeroDays as number) > 0)).toBe(true);
    const products = defaults.products as Json[];
    if (products.length > 0) {
      const cut = (await call('post', `${path}/${products[0].id as string}`).send(TRY).expect(200)).body as Json;
      expect(Array.isArray(cut.sales)).toBe(true);
      expect(Array.isArray(cut.zeroRanges)).toBe(true);
    }
    expect(codeOf(await call('post', path).send({ ...TRY, sensitivity: 1 }).expect(422))).toBe('FA253');
    expect(codeOf(await call('post', path).send({ ...TRY, floor: '10' }).expect(422))).toBe('FA253');
    expect(codeOf(await call('post', path).send({ ...TRY, minSales: 500 }).expect(422))).toBe('FA253');
    expect(codeOf(await call('post', path).send({ ...TRY, periodDays: 3 }).expect(422))).toBe('FA584');
    expect(codeOf(await call('post', path).send({ ...TRY, onlyAffected: 1 }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', `${path}/nada`).send(TRY).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', path, OPERATOR).send(TRY).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', `${path}/${BRANCH_CENTRO}`, OPERATOR).send(TRY).expect(403))).toBe('FA002');
  });

  it('calculadora, mínimo e máximo: dias por subcategoria (rede e filial), simulação e recusas', async () => {
    const DAYS = { aMin: 5, aMax: 10, bMin: 8, bMax: 15, cMin: 10, cMax: 20, dMin: 18, dMax: 35 };
    const coverage = `/admin/product-abc/coverage/${SUBCATEGORY}`;
    await call('put', coverage).send({ days: DAYS }).expect(200);
    await call('put', coverage).send({ branchId: BRANCH_CENTRO, days: { ...DAYS, aMax: 12 } }).expect(200);
    let list = (await call('get', `/admin/product-abc/coverage/${BRANCH_CENTRO}`).expect(200)).body as Json;
    expect(list).toMatchObject({ canManageGroup: true, canManageBranch: true });
    expect((list.rules as Json[]).find((row) => row.categoryId === SUBCATEGORY)).toMatchObject({ group: DAYS, branch: { ...DAYS, aMax: 12 } });
    await call('put', coverage).send({ branchId: BRANCH_CENTRO, days: null }).expect(200);
    expect((await call('post', '/admin/product-abc/coverage/fill').send({}).expect(200)).body).toMatchObject({ filled: expect.any(Number) });
    list = (await call('get', `/admin/product-abc/coverage/${BRANCH_CENTRO}`).expect(200)).body as Json;
    expect((list.rules as Json[]).every((row) => row.group !== null)).toBe(true);
    expect((list.rules as Json[]).find((row) => row.categoryId === SUBCATEGORY)).toMatchObject({ group: DAYS, branch: null });

    const path = `/admin/product-abc/minmax/${BRANCH_CENTRO}`;
    const TRY = { periodDays: 60, calendar: OPEN };
    const result = (await call('post', path).send({ ...TRY, search: '', status: '' }).expect(200)).body as Json;
    expect(result).toMatchObject({ periodDays: 60, workingDays: 60, total: expect.any(Number), below: expect.any(Number), noDays: expect.any(Number) });
    expect(result.total).toBe(result.below + result.within + result.above + result.noCurve + result.noDays);
    const below = (await call('post', path).send({ ...TRY, status: 'below' }).expect(200)).body as Json;
    expect((below.products as Json[]).every((row) => row.status === 'below' && (row.stock as number) < (row.minimum as number))).toBe(true);

    // Padrão da rede: grava, aparece na lista e só quem configura a rede muda.
    await call('put', '/admin/product-abc/coverage-default').send({ days: { ...DAYS, dMax: 40 } }).expect(200);
    list = (await call('get', `/admin/product-abc/coverage/${BRANCH_CENTRO}`).expect(200)).body as Json;
    expect(list.standard).toEqual({ ...DAYS, dMax: 40 });
    await call('put', '/admin/product-abc/coverage-default').send({ days: DAYS }).expect(200);
    expect(codeOf(await call('put', '/admin/product-abc/coverage-default').send({ days: { aMin: 1 } }).expect(422))).toBe('FA254');
    expect(codeOf(await call('put', '/admin/product-abc/coverage-default', OPERATOR).send({ days: DAYS }).expect(403))).toBe('FA002');
    expect(codeOf(await call('put', coverage).send({ days: { ...DAYS, aMin: 11 } }).expect(422))).toBe('FA254');
    expect(codeOf(await call('put', coverage).send({ days: { ...DAYS, dMax: 2.5 } }).expect(422))).toBe('FA254');
    expect(codeOf(await call('put', `/admin/product-abc/coverage/${CATEGORY}`).send({ days: DAYS }).expect(422))).toBe('FA254');
    expect(codeOf(await call('post', '/admin/product-abc/coverage/fill').send({ days: { aMin: 1 } }).expect(422))).toBe('FA254');
    expect(codeOf(await call('post', path).send({ ...TRY, status: 'outro' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', path).send({ ...TRY, sensitivity: 1 }).expect(422))).toBe('FA253');
    expect(codeOf(await call('post', path, OPERATOR).send(TRY).expect(403))).toBe('FA002');
    expect(codeOf(await call('put', coverage, OPERATOR).send({ days: DAYS }).expect(403))).toBe('FA002');
    expect(codeOf(await call('put', coverage, OPERATOR).send({ branchId: BRANCH_CENTRO, days: DAYS }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', '/admin/product-abc/coverage/fill', OPERATOR).send({}).expect(403))).toBe('FA002');
  });

  it('mínimo e máximo gravados: parâmetros, prévia, gravação, trava e o que o cadastro mostra', async () => {
    const settings = `/admin/product-abc/minmax-settings/${BRANCH_CENTRO}`;
    const GOOD = { sensitivity: 3, floor: 10, minSales: 5, autoEnabled: false };
    await call('put', settings).send(GOOD).expect(200);
    expect((await call('get', settings).expect(200)).body).toMatchObject({ sensitivity: 3, floor: 10, minSales: 5, autoEnabled: false, canManage: true, saved: expect.any(Number), gaps: { noCurve: expect.any(Number), noCategory: expect.any(Number), noDays: expect.any(Number), ready: expect.any(Number), curveRan: expect.any(Boolean) } });
    const preview = (await call('post', `/admin/product-abc/minmax-preview/${BRANCH_CENTRO}`).expect(200)).body as Json;
    expect(preview).toMatchObject({ total: expect.any(Number), changed: expect.any(Number), up: expect.any(Number), down: expect.any(Number), locked: expect.any(Number) });
    const saved = (await call('post', `/admin/product-abc/minmax-save/${BRANCH_CENTRO}`).expect(200)).body as Json;
    expect(saved).toMatchObject({ changed: preview.changed, up: preview.up, down: preview.down });
    expect(((await call('post', `/admin/product-abc/minmax-preview/${BRANCH_CENTRO}`).expect(200)).body as Json).changed).toBe(0);
    expect(((await call('get', settings).expect(200)).body as Json).lastRunAt).not.toBeNull();

    const product = ((await call('get', '/admin/products?q=').expect(200)).body as Json[])[0].id as string;
    const lock = `/admin/product-abc/stock-levels/${BRANCH_CENTRO}/${product}`;
    await call('put', lock).send({ lock: { minimum: 3, maximum: 9 } }).expect(200);
    let levels = (await call('get', `/admin/product-abc/stock-levels/${product}`).expect(200)).body as Json[];
    expect(levels.find((row) => row.branch_id === BRANCH_CENTRO)).toMatchObject({ minimum: 3, maximum: 9, locked: true, can_manage: true });
    await call('put', lock).send({ lock: null }).expect(200);
    levels = (await call('get', `/admin/product-abc/stock-levels/${product}`).expect(200)).body as Json[];
    const here = levels.find((row) => row.branch_id === BRANCH_CENTRO) as Json;
    expect(here.locked).toBe(false);
    expect((here.history as Json[])[0]).toMatchObject({ reason: 'unlock', fromMinimum: 3, fromMaximum: 9 });

    const shelf = `/admin/product-abc/stock-shelf/${BRANCH_CENTRO}`;
    expect((await call('put', shelf).send({ items: [{ productId: product, financing: 15, facing: 6 }] }).expect(200)).body).toEqual({ changed: 1 });
    levels = (await call('get', `/admin/product-abc/stock-levels/${product}`).expect(200)).body as Json[];
    expect(levels.find((row) => row.branch_id === BRANCH_CENTRO)).toMatchObject({ financing: 15, facing: 6 });
    const filled = (await call('get', `${shelf}?filled=1`).expect(200)).body as Json;
    expect(filled).toMatchObject({ canManage: true, products: expect.arrayContaining([expect.objectContaining({ id: product, financing: 15, facing: 6 })]) });
    expect(((await call('get', `${shelf}?q=${encodeURIComponent('nada com este nome')}`).expect(200)).body as Json)).toMatchObject({ total: 0, products: [] });
    expect(codeOf(await call('get', `${shelf}?category=x`).expect(422))).toBe('FA005');
    const dated = { productId: product, financing: 15, facing: 6, financingUntil: '2030-01-31', facingUntil: null };
    expect((await call('put', shelf).send({ items: [dated] }).expect(200)).body).toEqual({ changed: 1 });
    levels = (await call('get', `/admin/product-abc/stock-levels/${product}`).expect(200)).body as Json[];
    expect(levels.find((row) => row.branch_id === BRANCH_CENTRO)).toMatchObject({ financing_until: '2030-01-31', facing_until: null, financing_expired: false });
    expect(codeOf(await call('put', shelf).send({ items: [{ ...dated, facingUntil: '31/01/2030' }] }).expect(422))).toBe('FA412');
    expect(codeOf(await call('put', shelf).send({ items: [{ ...dated, facingUntil: '2030-02-31' }] }).expect(422))).toBe('FA412');
    expect((await call('put', shelf).send({ items: [{ productId: product, financing: 0, facing: 0, financingUntil: null }] }).expect(200)).body).toEqual({ changed: 1 });
    expect(codeOf(await call('put', shelf).send({ items: [] }).expect(422))).toBe('FA412');
    expect(codeOf(await call('put', shelf).send({ items: [{ productId: product, financing: 1.5, facing: 0 }] }).expect(422))).toBe('FA412');
    expect(codeOf(await call('put', shelf, OPERATOR).send({ items: [{ productId: product, financing: 1, facing: 0 }] }).expect(403))).toBe('FA002');
    expect(codeOf(await call('put', lock).send({ lock: { minimum: 9, maximum: 3 } }).expect(422))).toBe('FA255');
    expect(codeOf(await call('put', lock).send({ lock: { minimum: 1.5, maximum: 3 } }).expect(422))).toBe('FA255');
    expect(codeOf(await call('put', lock).send({ lock: { minimum: 1 } }).expect(422))).toBe('FA255');
    expect(codeOf(await call('put', settings).send({ ...GOOD, sensitivity: 1 }).expect(422))).toBe('FA253');
    expect(codeOf(await call('put', settings).send({ sensitivity: 3, floor: 10, minSales: 5 }).expect(422))).toBe('FA253');
    const audit = `/admin/product-abc/stock-audit/${product}`;
    const changes = (await call('get', `${audit}?branch=${BRANCH_CENTRO}&type=lock`).expect(200)).body as Json;
    expect(changes).toMatchObject({ perPage: 50 });
    expect((changes.items as Json[])[0]).toMatchObject({ field: 'lock', from: true, to: false, reason: 'unlock' });
    for (const query of ['type=nada', 'page=0', 'branch=x']) expect(codeOf(await call('get', `${audit}?${query}`).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/product-abc/stock-levels/nada').expect(422))).toBe('FA005');
    expect(codeOf(await call('put', settings, OPERATOR).send(GOOD).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', `/admin/product-abc/minmax-preview/${BRANCH_CENTRO}`, OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', `/admin/product-abc/minmax-save/${BRANCH_CENTRO}`, OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('put', lock, OPERATOR).send({ lock: { minimum: 1, maximum: 2 } }).expect(403))).toBe('FA002');
  });

  it('recalcular agora, a lista por curva, a curva do produto e a rotina', async () => {
    expect(codeOf(await call('post', `/admin/product-abc/recalculate/${BRANCH_CENTRO}`, OPERATOR).expect(403))).toBe('FA002');
    expect((await call('post', `/admin/product-abc/recalculate/${BRANCH_CENTRO}`).expect(200)).body).toMatchObject({ changed: expect.any(Number) });
    const all = (await call('get', `/admin/product-abc/products?branch=${BRANCH_CENTRO}`).expect(200)).body as Json[];
    expect(Array.isArray(all)).toBe(true);
    expect(codeOf(await call('get', `/admin/product-abc/products?branch=${BRANCH_CENTRO}&curve=E`).expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/product-abc/products?branch=nada').expect(422))).toBe('FA005');
    for (const curve of ['A', 'B', 'C', 'D']) {
      const rows = (await call('get', `/admin/product-abc/products?branch=${BRANCH_CENTRO}&curve=${curve}`).expect(200)).body as Json[];
      expect(rows.every((row) => row.curve === curve)).toBe(true);
    }
    if (all.length > 0) {
      const curves = (await call('get', `/admin/product-abc/products/${all[0].product_id as string}`).expect(200)).body as Json[];
      expect(curves).toEqual(expect.arrayContaining([expect.objectContaining({ branch_id: BRANCH_CENTRO, curve: all[0].curve })]));
    }
    // A lista de produtos traz a curva e filtra por ela.
    const listed = (await call('get', '/admin/products?q=').expect(200)).body as Json[];
    expect(listed.every((row) => Array.isArray(row.curves))).toBe(true);
    const onlyA = (await call('get', '/admin/products?q=&curva=A').expect(200)).body as Json[];
    expect(onlyA.every((row) => (row.curves as Json[]).some((entry) => entry.curve === 'A'))).toBe(true);
    const without = (await call('get', '/admin/products?q=&curva=none').expect(200)).body as Json[];
    expect(without.every((row) => (row.curves as Json[]).length === 0)).toBe(true);
    expect(codeOf(await call('get', '/admin/products?q=&curva=Z').expect(422))).toBe('FA005');
    const result = await app.get(AbcService).tick();
    expect(result).toMatchObject({ runs: expect.any(Number), changed: expect.any(Number) });
  });
});
