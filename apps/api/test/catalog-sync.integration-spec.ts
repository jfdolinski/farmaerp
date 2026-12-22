// Catálogo externo direto, contra o banco real e um Catálogo falso (HTTP local): chave por filial
// (conferida e cifrada), busca direta com a chave da filial do usuário, atualização do dia (uma
// chamada, só os itens guardados), item que saiu, imagens e tributação dos vinculados e a Plataforma.
// Nada sai para o Catálogo de verdade.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { createServer, IncomingMessage, Server } from 'node:http';
import { AddressInfo } from 'node:net';
import { randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import pg from 'pg';
import sharp from 'sharp';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { CatalogSyncService } from './../src/catalog/catalog-sync.service.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const COMPANY = '019a0000-0000-7000-8000-000000000002';
const SUL = '019a0000-0000-7000-8000-000000000006';
const KEY_CENTRO = 'cat_chave_do_centro_123';
const KEY_SUL = 'cat_chave_do_sul_456';
const KEY_SUSPENDED = 'cat_empresa_suspensa_789';
type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

/** GTIN-13 com dígito certo, ao acaso. */
function gtin(): string {
  let base = '789';
  for (let i = 0; i < 9; i += 1) base += String(randomInt(10));
  const total = base.split('').reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

describe('cópia do Catálogo externo contra o banco real', () => {
  let app: INestApplication<App>;
  let catalog: Server;
  let base: string;
  let service: CatalogSyncService;
  const sessions = new Map<string, string>();
  const ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const requests: { path: string; key: string | undefined; etag: string | undefined }[] = [];
  // O que o Catálogo falso tem.
  let items: Json[] = [];
  let version = 1;
  // Rota do código de barras fora do ar (vínculo na hora sem resposta).
  let barcodeDown = false;
  let png: Buffer;
  let linkedProduct = '';
  const run = randomInt(1e6, 9e6);
  const codes = { dorflex: gtin(), rivotril: gtin(), saiu: gtin(), novo: gtin(), desconhecido: gtin() };

  const admin = (method: 'get' | 'post' | 'put' | 'patch' | 'delete', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const etag = () => `W/"${run}-v${version}"`;

  function answer(req: IncomingMessage): { status: number; body?: unknown; headers?: Record<string, string>; raw?: Buffer } {
    const url = new URL(req.url ?? '/', base);
    if (url.pathname.startsWith('/files/')) return { status: 200, raw: png, headers: { 'Content-Type': 'image/png' } };
    const key = req.headers['x-api-key'];
    if (key === KEY_SUSPENDED) return { status: 403, body: { error: 'Empresa suspensa' } };
    if (key !== KEY_CENTRO && key !== KEY_SUL) return { status: 401, body: { error: 'Chave inválida' } };
    if (url.pathname === '/api/v1/categories') return { status: 200, body: [] };
    if (url.pathname === '/api/v1/catalog.json') {
      if (req.headers['if-none-match'] === etag()) return { status: 304, headers: { ETag: etag() } };
      return { status: 200, body: { generated_at: new Date().toISOString(), total: items.length, items }, headers: { ETag: etag() } };
    }
    const productOf = /^\/api\/v1\/products\/(\d+)$/.exec(url.pathname)?.[1];
    if (productOf) {
      const found = items.find((item) => String(item.id) === productOf);
      return found ? { status: 200, body: found } : { status: 404, body: { error: 'Produto não encontrado' } };
    }
    // Tabelas fiscais: NCM com a regra de cada estado e NBS com as alíquotas por município.
    if (url.pathname === '/api/v1/ncm') {
      return { status: 200, body: { generated_at: new Date().toISOString(), total: 1, items: [{
        code: '30049099', description: 'Outros medicamentos', active: true,
        states: { SP: { cest: '1300100', cfop: '5405', cst_icms: '60', cst_pis: '04', pis_rate: '0', cst_cofins: '04', cofins_rate: '0', updated_at: '2026-12-08T10:00:00Z' } },
      }] } };
    }
    if (url.pathname === '/api/v1/nbs') {
      return { status: 200, body: { generated_at: new Date().toISOString(), total: 1, items: [{
        code: '123011100', description: 'Aplicação de injetáveis', item_lc116: '04.03', iss_rate: '5', cst_pis: '01', pis_rate: '0.65',
        cst_cofins: '01', cofins_rate: '3', municipalities: [{ ibge: '', iss_rate: '2' }],
      }] } };
    }
    if (url.pathname === '/api/v1/products') {
      const words = (url.searchParams.get('q') ?? '').toLowerCase().split(/\s+/).filter(Boolean);
      const found = items.filter((item) => words.every((w) => String(item.name).toLowerCase().includes(w)));
      return { status: 200, body: { total: found.length, page: 1, limit: 20, items: found } };
    }
    const barcode = /^\/api\/v1\/barcodes\/(\d+)$/.exec(url.pathname)?.[1];
    if (barcode) {
      if (barcodeDown) return { status: 503, body: { error: 'Fora do ar' } };
      const found = items.find((item) => (item.barcodes as Json[]).some((b) => b.code === barcode));
      if (found) return { status: 200, body: found };
      // Produto inativo lá: 404, e não é recriado.
      if (barcode === codes.saiu) return { status: 404, body: { error: 'Código de barras não encontrado' } };
      // Código desconhecido: o Catálogo cria o cadastro provisório e devolve como pendente.
      return { status: 200, body: { id: run + 900, name: `PRODUTO NÃO CADASTRADO ${barcode}`, barcodes: [{ code: barcode }], images: [{ url: `${base}/padrao/10.png`, placeholder: true }], pending: true, active: true } };
    }
    return { status: 404, body: { error: 'Rota não encontrada' } };
  }

  beforeAll(async () => {
    png = await sharp({ create: { width: 1200, height: 900, channels: 3, background: '#2266aa' } }).png().toBuffer();
    catalog = createServer((req, res) => {
      requests.push({ path: req.url ?? '', key: req.headers['x-api-key'] as string | undefined, etag: req.headers['if-none-match'] as string | undefined });
      const { status, body, headers = {}, raw } = answer(req);
      res.writeHead(status, { ...(body !== undefined ? { 'Content-Type': 'application/json' } : {}), ...headers });
      res.end(raw ?? (body !== undefined ? JSON.stringify(body) : undefined));
    });
    await new Promise<void>((resolve) => catalog.listen(0, '127.0.0.1', resolve));
    base = `http://127.0.0.1:${(catalog.address() as AddressInfo).port}`;
    items = [
      {
        id: run + 1, name: `Dorflex C/10 Comp ${run}`, brand: 'Dorflex', manufacturer: 'Sanofi', category: 'Medicamento', anvisa_registry: '1030000850011', med_controlled: '',
        ncm: '30049099', cest: '1300100', tax_origin: '0', actives: [{ name: 'dipirona', concentration: '300 mg' }], barcodes: [{ code: codes.dorflex }],
        images: [{ url: `${base}/files/dorflex.png` }], pending: false, active: true,
      },
      {
        id: run + 2, name: `Rivotril 2mg ${run}`, manufacturer: 'Roche', med_controlled: 'B1', barcodes: [{ code: codes.rivotril }],
        images: [{ url: `${base}/padrao/10.png`, placeholder: true }], pending: false, active: true,
      },
      { id: run + 3, name: `Sai do catálogo ${run}`, barcodes: [{ code: codes.saiu }], images: [], pending: false, active: true },
    ];

    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger).useValue(new AppLogger(createPinoLogger(new Writable({ write: (_c, _e, cb) => cb() })))).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    service = app.get(CatalogSyncService);
    for (const email of [ADMIN, MANAGER, OPERATOR]) {
      sessions.set(email, ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: PASSWORD }).expect(200)).body as Json).token as string);
    }
  });

  afterAll(async () => {
    for (const branch of [CENTRO, SUL]) await admin('delete', `/admin/catalog-keys/${branch}`).expect(200);
    service.useCatalog(null);
    await app.close();
    await new Promise((resolve) => catalog.close(resolve));
  });

  it('sem o endereço do Catálogo, a Plataforma vê a ligação desligada; chave e "Atualizar agora" avisam', async () => {
    service.useCatalog(null);
    expect((await admin('get', '/platform/catalog-sync').expect(200)).body).toMatchObject({ configured: false });
    expect(codeOf(await admin('post', '/platform/catalog-sync/run').expect(409))).toBe('FA228');
    expect(codeOf(await admin('put', `/admin/catalog-keys/${CENTRO}`).send({ key: KEY_CENTRO }).expect(409))).toBe('FA228');
    expect(codeOf(await admin('get', '/platform/catalog-sync', MANAGER).expect(403))).toBe('FA002');
    expect(codeOf(await admin('post', '/platform/catalog-sync/run', MANAGER).expect(403))).toBe('FA002');
    service.useCatalog(base);
  });

  it('chave por filial: conferida no Catálogo antes de guardar; a lista mostra só o começo', async () => {
    const before = requests.length;
    expect(codeOf(await admin('put', `/admin/catalog-keys/${CENTRO}`).send({ key: 'curta' }).expect(422))).toBe('FA231');
    expect(codeOf(await admin('put', `/admin/catalog-keys/${CENTRO}`).send({ key: 123 }).expect(422))).toBe('FA231');
    // Sem a permissão do certificado: recusa antes de falar com o Catálogo.
    expect(codeOf(await admin('put', `/admin/catalog-keys/${CENTRO}`, OPERATOR).send({ key: KEY_CENTRO }).expect(403))).toBe('FA002');
    expect(requests.length).toBe(before);
    expect(codeOf(await admin('put', `/admin/catalog-keys/${CENTRO}`).send({ key: 'cat_chave_que_nao_existe' }).expect(422))).toBe('FA229');
    expect(codeOf(await admin('put', `/admin/catalog-keys/${CENTRO}`).send({ key: KEY_SUSPENDED }).expect(422))).toBe('FA229');
    expect((await admin('put', `/admin/catalog-keys/${CENTRO}`).send({ key: ` ${KEY_CENTRO} ` }).expect(200)).body).toEqual({ keyPrefix: 'cat_chav' });
    expect(requests.at(-1)).toMatchObject({ path: '/api/v1/categories', key: KEY_CENTRO });
    await admin('put', `/admin/catalog-keys/${SUL}`).send({ key: KEY_SUL }).expect(200);
    const list = (await admin('get', '/admin/catalog-keys').expect(200)).body as Json;
    expect(list.configured).toBe(true);
    expect(list.branches.find((b: Json) => b.branch_id === CENTRO)).toMatchObject({ key_prefix: 'cat_chav', can_manage: true });
    expect(JSON.stringify(list)).not.toContain(KEY_CENTRO);
    // Catálogo fora do ar na conferência: FA230.
    service.useCatalog('http://127.0.0.1:1');
    expect(codeOf(await admin('put', `/admin/catalog-keys/${SUL}`).send({ key: KEY_SUL }).expect(503))).toBe('FA230');
    service.useCatalog(base);
  });

  const offline = async (fn: () => Promise<void>) => {
    service.useCatalog('http://127.0.0.1:1');
    try {
      await fn();
    } finally {
      service.useCatalog(base);
    }
  };
  const find = async (q: string) => (await admin('get', `/admin/catalog?q=${encodeURIComponent(q)}`).expect(200)).body as Json[];

  it('busca direta: texto vai à busca do Catálogo e código à rota do código, com a chave da filial do usuário', async () => {
    const before = requests.length;
    const byName = await find(`dorflex ${run}`);
    expect(byName).toHaveLength(1);
    expect(byName[0]).toMatchObject({ name: `DORFLEX C/10 COMP ${run}`, manufacturer: 'SANOFI', brand: 'DORFLEX', department: 'MEDICAMENTO', active_ingredient: 'DIPIRONA 300 MG', ncm: '30049099', pending: false });
    const search = requests.slice(before).find((r) => r.path.startsWith('/api/v1/products?'));
    expect(search?.path).toContain('limit=20');
    expect([KEY_CENTRO, KEY_SUL]).toContain(search?.key);
    // A lista inteira não é baixada na busca.
    expect(requests.slice(before).some((r) => r.path === '/api/v1/catalog.json')).toBe(false);
    const byCode = await find(codes.rivotril);
    expect(byCode[0]).toMatchObject({ controlled_class: 'B1', manufacturer: 'ROCHE' });
    expect(requests.at(-1)?.path).toBe(`/api/v1/barcodes/${codes.rivotril}`);
    // A mesma busca vai de novo ao Catálogo (é sempre direta); uma letra só não sai.
    const again = requests.length;
    await find(codes.rivotril);
    expect(requests.length).toBe(again + 1);
    await find('d');
    expect(requests.length).toBe(again + 1);
  });

  it('código desconhecido lá volta pendente e não vincula', async () => {
    const unknown = await find(codes.desconhecido);
    expect(unknown).toEqual([expect.objectContaining({ name: `PRODUTO NÃO CADASTRADO ${codes.desconhecido}`, pending: true })]);
    const refused = await admin('post', '/admin/products').send({ displayName: `Teste pendente ${run}`, barcode: gtin(), catalogProductId: unknown[0].id }).expect(409);
    expect(codeOf(refused)).toBe('FA226');
  });

  it('Catálogo fora do ar na busca: procura no que já está guardado aqui', async () => {
    await offline(async () => {
      expect((await find(codes.rivotril))[0]).toMatchObject({ manufacturer: 'ROCHE' });
      expect(await find(codes.novo)).toEqual([]);
    });
  });

  it('atualização do dia: uma chamada com uma chave só; muda só o que está guardado; o resto da lista é descartado; o que saiu some', async () => {
    version += 1;
    // Novo na lista e nunca buscado: não entra.
    items = [{ ...items[0], name: `Dorflex C/30 Comp ${run}` }, items[1], { id: run + 4, name: `Novo nunca buscado ${run}`, barcodes: [{ code: codes.novo }], images: [], pending: false, active: true }];
    const before = requests.length;
    expect(await service.sync('manual')).toBe('updated');
    expect(requests.slice(before).filter((r) => r.path === '/api/v1/catalog.json')).toHaveLength(1);
    const status = (await admin('get', '/platform/catalog-sync').expect(200)).body as Json;
    // Dorflex mudou lá; Rivotril igual; o novo não é guardado.
    expect(status.runs[0]).toMatchObject({ trigger: 'manual', status: 'updated', items: 1, changed: 1 });
    await offline(async () => {
      expect(await find(codes.rivotril)).toHaveLength(1);
      expect(await find(codes.novo)).toEqual([]);
      expect((await find(`dorflex ${run}`))[0].name).toBe(`DORFLEX C/30 COMP ${run}`);
    });
    // Lista igual: 304, nada muda.
    expect(await service.sync('manual')).toBe('unchanged');
    // Saiu da lista: some da busca daqui.
    version += 1;
    items = [items[0], items[2]];
    expect(await service.sync('manual')).toBe('updated');
    await offline(async () => {
      expect(await find(codes.rivotril)).toEqual([]);
    });
  });

  it('a automática não busca de novo no mesmo dia', async () => {
    const before = requests.length;
    expect(await service.sync('schedule')).toBe('busy');
    expect(requests.length).toBe(before);
  });

  it('Catálogo fora do ar na atualização: tenta a chave da outra filial e fica como falha, sem marcar nada como fora', async () => {
    await offline(async () => {
      expect(await service.sync('manual')).toBe('failed');
      const status = (await admin('get', '/platform/catalog-sync').expect(200)).body as Json;
      expect(status.runs.slice(0, 2).map((r: Json) => r.status)).toEqual(['failed', 'failed']);
      expect(status.runs[0]).toMatchObject({ message: 'O Catálogo não respondeu.' });
      expect(JSON.stringify(status)).not.toContain(KEY_CENTRO);
      expect(await find(codes.dorflex)).toHaveLength(1);
    });
  });

  it('sem chave nas filiais, a busca não sai e a atualização não começa', async () => {
    await admin('delete', `/admin/catalog-keys/${CENTRO}`).expect(200);
    await admin('delete', `/admin/catalog-keys/${SUL}`).expect(200);
    const before = requests.length;
    expect(await find(gtin())).toEqual([]);
    expect(await service.sync('manual')).toBe('no_key');
    expect(requests.length).toBe(before);
    const status = (await admin('get', '/platform/catalog-sync').expect(200)).body as Json;
    expect(status.withoutKey).toEqual(expect.arrayContaining([expect.stringContaining('LOJA CENTRO')]));
    await admin('put', `/admin/catalog-keys/${CENTRO}`).send({ key: KEY_CENTRO }).expect(200);
    await admin('put', `/admin/catalog-keys/${SUL}`).send({ key: KEY_SUL }).expect(200);
  });
  it('imagens: só do item vinculado, reduzidas para o caixa, sem a chave', async () => {
    const dorflex = ((await admin('get', `/admin/catalog?q=${codes.dorflex}`).expect(200)).body as Json[])[0];
    expect(await service.syncImages()).toBe(0);
    linkedProduct = ((await admin('post', '/admin/products').send({ displayName: `Dorflex vinculado ${run}`, barcode: gtin(), catalogProductId: dorflex.id }).expect(201)).body as Json).id as string;
    expect(await service.syncImages()).toBe(1);
    // O cadastro do produto mostra o fabricante, a marca e o departamento do Catálogo.
    expect((await admin('get', `/admin/products/${linkedProduct}`).expect(200)).body).toMatchObject({
      catalog_manufacturer: 'SANOFI', catalog_brand: 'DORFLEX', catalog_department: 'MEDICAMENTO',
    });
    expect(requests.some((r) => r.path === '/files/dorflex.png' && r.key === undefined)).toBe(true);
    const again = ((await admin('get', `/admin/catalog?q=${codes.dorflex}`).expect(200)).body as Json[])[0];
    expect(again.main_image_id).toEqual(expect.any(String));
    const binary = (path: string) => admin('get', path).buffer(true).parse((res, done) => {
      const chunks: Buffer[] = [];
      res.on('data', (chunk: Buffer) => chunks.push(chunk));
      res.on('end', () => done(null, Buffer.concat(chunks)));
    }).expect(200);
    const full = await sharp((await binary(`/admin/catalog-images/${again.main_image_id}/full`)).body as Buffer).metadata();
    const thumb = await sharp((await binary(`/admin/catalog-images/${again.main_image_id}/thumb`)).body as Buffer).metadata();
    expect([full.format, full.width, full.height]).toEqual(['webp', 800, 600]);
    expect([thumb.width, thumb.height]).toEqual([200, 150]);
    expect(await service.syncImages()).toBe(0);
    const status = (await admin('get', '/platform/catalog-sync').expect(200)).body as Json;
    expect(status.imagesDue).toBe(0);
  });

  it('tributação: as tabelas de NCM e NBS vêm numa chamada cada; o produto recebe a regra do NCM no estado, com o CST convertido para o Simples', async () => {
    const regime = await admin('patch', `/admin/fiscal/companies/${COMPANY}/regime`).send({ regime: 1 });
    expect(regime.status, JSON.stringify(regime.body)).toBe(200);
    const before = requests.length;
    expect(await service.syncFiscalTables('manual')).toEqual({ ncm: 'updated', nbs: 'updated' });
    const paths = requests.slice(before).map((r) => r.path);
    expect(paths.filter((p) => p === '/api/v1/ncm')).toHaveLength(1);
    expect(paths.filter((p) => p === '/api/v1/nbs')).toHaveLength(1);
    expect(paths.some((p) => p.includes('/tax'))).toBe(false);
    expect([KEY_CENTRO, KEY_SUL]).toContain(requests[before].key);
    const rules = (await admin('get', `/admin/products/${linkedProduct}/tax`).expect(200)).body as Json[];
    expect(rules.find((r) => r.branch_id === CENTRO)).toMatchObject({
      status: 'ok', source: 'ncm', ncm: '30049099', cest: '1300100', cfop: '5405', icms_csosn: '500', icms_cst: null, origin: 0, pis_cst: '04',
    });
    // A rotina do dia não baixa de novo no mesmo dia.
    const again = requests.length;
    expect(await service.syncFiscalTables('schedule')).toEqual({ ncm: 'busy', nbs: 'busy' });
    expect(requests.length).toBe(again);
    const tables = (await admin('get', '/admin/fiscal/tables').expect(200)).body as Json;
    expect(tables.configured).toBe(true);
    expect((tables.tables as Json[]).find((t) => t.kind === 'ncm')).toMatchObject({ status: 'ok', total: 1 });
    const coverage = (await admin('get', '/admin/fiscal/tax-coverage').expect(200)).body as Json[];
    expect(coverage.find((r) => r.branch_id === CENTRO)).toMatchObject({ has_catalog_key: true, catalog_waiting: '0' });
    const problems = (await admin('get', `/admin/fiscal/branches/${CENTRO}/catalog-tax-problems`).expect(200)).body as Json[];
    expect(problems.some((p) => p.product_id === linkedProduct)).toBe(false);
    // "Atualizar agora" das tabelas: quem configura o fiscal; o operador não.
    const now = requests.length;
    expect((await admin('post', '/admin/fiscal/tables/refresh').expect(202)).body).toEqual({ started: true });
    await service.lastTables;
    expect(requests.slice(now).filter((r) => r.path === '/api/v1/ncm')).toHaveLength(1);
    expect(codeOf(await admin('post', '/admin/fiscal/tables/refresh', OPERATOR).expect(403))).toBe('FA002');
  });

  it('controle por produto: atualizar, bloquear (a cópia só muda a pedido), voltar a seguir, desvincular e a auditoria', async () => {
    // Item novo lá, achado na busca e vinculado a um produto (um produto por item no grupo).
    const code = gtin();
    items = [...items, { ...items[0], id: run + 7, name: `Controle C/20 ${run}`, actives: [], barcodes: [{ code }] }];
    const dorflex = (await find(code))[0];
    const productId = ((await admin('post', '/admin/products').send({ displayName: `Controle ${run}`, barcode: gtin(), catalogProductId: dorflex.id }).expect(201)).body as Json).id as string;
    const detail = async () => (await admin('get', `/admin/products/${productId}`).expect(200)).body as Json;
    expect((await detail()).catalog_state).toMatchObject({ mode: 'linked', external_id: String(run + 7) });

    // Atualizar o vinculado: busca o item lá (a tributação vem da tabela de NCM, não por produto).
    let before = requests.length;
    expect((await admin('post', `/admin/products/${productId}/catalog/refresh`).expect(200)).body).toEqual({ status: 'ok', mode: 'linked' });
    expect(requests.slice(before).map((r) => r.path)).toContain(`/api/v1/products/${run + 7}`);
    expect(requests.slice(before).some((r) => r.path.includes('/tax'))).toBe(false);

    // Bloquear: o Catálogo muda o nome, a rotina do dia atualiza o item, mas o produto fica como estava.
    await admin('post', `/admin/products/${productId}/catalog/block`).expect(200);
    expect((await detail()).catalog_state.mode).toBe('blocked');
    const kept = (await detail()).catalog_name as string;
    version += 1;
    items = items.map((item) => (item.id === run + 7 ? { ...item, name: `Controle Novo Nome ${run}` } : item));
    expect(await service.sync('manual')).toBe('updated');
    expect((await detail()).catalog_name).toBe(kept);
    // Atualizar a pedido: a cópia recebe o nome novo; a tributação continua pelo NCM.
    before = requests.length;
    expect((await admin('post', `/admin/products/${productId}/catalog/refresh`).expect(200)).body).toEqual({ status: 'ok', mode: 'blocked' });
    expect((await detail()).catalog_name).toBe(`CONTROLE NOVO NOME ${run}`);
    expect(requests.slice(before).some((r) => r.path.includes('/tax'))).toBe(false);
    expect(((await admin('get', `/admin/products/${productId}/tax`).expect(200)).body as Json[]).find((r) => r.branch_id === CENTRO)).toMatchObject({ status: 'ok', cfop: '5405' });

    // Catálogo fora do ar: FA235; item que não está mais lá: FA234. O produto continua como estava.
    await offline(async () => {
      expect(codeOf(await admin('post', `/admin/products/${productId}/catalog/refresh`).expect(503))).toBe('FA235');
    });
    const saved = items;
    items = items.filter((item) => item.id !== run + 7);
    expect(codeOf(await admin('post', `/admin/products/${productId}/catalog/unblock`).expect(409))).toBe('FA234');
    items = saved;
    expect((await detail()).catalog_state.mode).toBe('blocked');

    // Voltar a seguir o Catálogo.
    await admin('post', `/admin/products/${productId}/catalog/unblock`).expect(200);
    expect((await detail()).catalog_state).toMatchObject({ mode: 'linked', item_id: dorflex.id });

    // Desvincular: fica com os dados como próprios; atualizar não vale mais.
    await admin('post', `/admin/products/${productId}/catalog/detach`).expect(200);
    expect((await detail()).catalog_state).toMatchObject({ mode: 'detached', external_id: null });
    expect(codeOf(await admin('post', `/admin/products/${productId}/catalog/refresh`).expect(409))).toBe('FA232');
    expect(codeOf(await admin('post', `/admin/products/${productId}/catalog/block`).expect(409))).toBe('FA232');
    // Sem permissão de cadastrar produto: FA002.
    expect(codeOf(await admin('post', `/admin/products/${productId}/catalog/detach`, OPERATOR).expect(403))).toBe('FA002');

    const history = (await admin('get', `/admin/products/${productId}/catalog-history`).expect(200)).body as Json[];
    expect(history.map((h) => h.kind)).toEqual(['detached', 'unblocked', 'refreshed', 'blocked', 'refreshed', 'linked']);
  });

  it('atualizar em lote: registra nos vinculados e busca a lista do Catálogo em segundo plano', async () => {
    const before = requests.length;
    const body = (await admin('post', '/admin/catalog/refresh-linked').expect(202)).body as Json;
    expect(body.products).toBeGreaterThanOrEqual(1);
    await service.lastRefresh;
    expect(requests.slice(before).filter((r) => r.path === '/api/v1/catalog.json')).toHaveLength(1);
    const history = (await admin('get', `/admin/products/${linkedProduct}/catalog-history`).expect(200)).body as Json[];
    expect(history[0].kind).toBe('refreshed');
    expect(codeOf(await admin('post', '/admin/catalog/refresh-linked', OPERATOR).expect(403))).toBe('FA002');
  });

  it('todos os campos do Catálogo e o serviço: tipo e unidade na busca, detalhes no produto, tributação pela NBS', async () => {
    // A filial Centro precisa do município (código IBGE).
    const overview = (await admin('get', '/admin/structure').expect(200)).body as Json;
    const branch = (overview.branches as Json[]).find((row) => row.id === CENTRO)!;
    if (!branch.city_code) {
      await admin('patch', `/admin/structure/branches/${CENTRO}`).send({
        name: branch.name, cnpj: branch.cnpj, state: branch.state ?? 'SP', postalCode: branch.postal_code ?? '01001000',
        street: branch.street ?? 'Rua das Flores', streetNumber: branch.street_number ?? '100', district: branch.district ?? 'Centro',
        city: branch.city ?? 'São Paulo', cityCode: '3550308', phone: branch.phone ?? '1133334444',
      }).expect(200);
    }
    const city = ((await admin('get', '/admin/structure').expect(200)).body as Json).branches.find((row: Json) => row.id === CENTRO).city_code as string;
    const code = gtin();
    items = [...items, {
      id: run + 9, name: `Aplicação de injetável ${run}`, tax_type: 'service', unit: 'UN', description: 'Aplicação feita na farmácia',
      nbs: '123011100', tax_class: { id: 2, code: '200028', name: 'Saúde' }, barcodes: [{ code }], images: [], pending: false, active: true,
    }];
    const found = (await find(code))[0];
    expect(found).toMatchObject({ unit: 'UN', tax_type: 'service' });
    const productId = ((await admin('post', '/admin/products').send({ displayName: `Aplicação ${run}`, barcode: gtin(), catalogProductId: found.id, kind: 'service' }).expect(201)).body as Json).id as string;
    const detail = (await admin('get', `/admin/products/${productId}`).expect(200)).body as Json;
    expect(detail).toMatchObject({
      catalog_tax_type: 'service',
      catalog_details: { unit: 'UN', description: 'Aplicação feita na farmácia', nbs: '123011100', tax_class: { code: '200028', name: 'Saúde' } },
    });
    // A tributação do serviço vem da tabela de NBS (a regra de todos os municípios vale para a filial).
    expect((await service.syncFiscalTables('manual')).nbs).toBe('updated');
    const rows = (await admin('get', `/admin/products/${productId}/service-tax`).expect(200)).body as Json[];
    expect(rows.find((r) => r.branch_id === CENTRO)).toMatchObject({ city_code: city, status: 'ok', lc116_item: '04.03', iss_rate: '2.0000', nbs: '123011100' });
    expect(codeOf(await admin('get', '/admin/products/019a0000-0000-7000-8000-00000000ffff/service-tax').expect(404))).toBe('FA006');
  });

  it('fila: volta ao estoque atualiza só aquele produto; falha fica na fila; muitos de uma vez usam a lista inteira', async () => {
    const pool = new pg.Pool({
      host: process.env.DB_HOST ?? '127.0.0.1', port: Number(process.env.DB_PORT ?? 5432), user: 'farmaerp_migrator',
      password: process.env.FARMAERP_MIGRATOR_PASSWORD, database: process.env.DB_NAME,
    });
    try {
      // Só os pedidos deste caso.
      await pool.query("UPDATE catalog_refresh_request SET status = 'skipped', finished_at = now(), locked_until = NULL WHERE status = 'pending'");
      const before = items;
      const make = async (index: number) => {
        const external = { id: run + 1000 + index, name: `Fila ${run} ${index}`, ncm: '30049099', tax_origin: '0', barcodes: [{ code: gtin() }], images: [], pending: false, active: true };
        items = [...items, external];
        const [found] = await find(external.barcodes[0].code);
        const barcode = gtin();
        const id = ((await admin('post', '/admin/products').send({ displayName: external.name, barcode, catalogProductId: found.id }).expect(201)).body as Json).id as string;
        return { external, id, barcode };
      };
      // Pelo ajuste de verdade: saldo sem movimentação sujaria a conferência dos outros testes.
      const stock = (product: { barcode: string }) => admin('post', '/admin/stock/adjustments')
        .send({ productLookup: product.barcode, branchId: CENTRO, direction: 'in', quantity: 1, reason: 'Teste' }).expect(201);
      const nameOf = async (id: string) => (await pool.query('SELECT cp.name FROM product p JOIN catalog_product cp ON cp.id = p.catalog_product_id WHERE p.id = $1', [id])).rows[0].name as string;
      const rename = (externalId: number, name: string) => { items = items.map((item) => (item.id === externalId ? { ...item, name } : item)); };

      const one = await make(0);
      rename(one.external.id, `Mudou ${run}`);
      await stock(one);
      // Catálogo fora do ar: continua na fila.
      await offline(async () => { expect(await service.syncRequests()).toBe(0); });
      expect((await pool.query("SELECT attempts FROM catalog_refresh_request WHERE product_id = $1 AND status = 'pending'", [one.id])).rows).toEqual([{ attempts: 1 }]);
      await pool.query('UPDATE catalog_refresh_request SET next_attempt_at = now() WHERE product_id = $1', [one.id]);
      let from = requests.length;
      expect(await service.syncRequests()).toBe(1);
      expect(await nameOf(one.id)).toBe(`MUDOU ${run}`);
      let paths = requests.slice(from).map((r) => r.path);
      expect(paths).toContain(`/api/v1/products/${one.external.id}`);
      expect(paths).not.toContain('/api/v1/catalog.json');
      // Fila vazia: nem chama o Catálogo.
      from = requests.length;
      expect(await service.syncRequests()).toBe(0);
      expect(requests.length).toBe(from);

      const many: Awaited<ReturnType<typeof make>>[] = [];
      for (let i = 1; i <= 31; i += 1) many.push(await make(i));
      rename(many[4].external.id, `Mudou em lote ${run}`);
      items = items.filter((item) => item.id !== many[5].external.id);
      for (const product of many) await stock(product);
      from = requests.length;
      expect(await service.syncRequests()).toBe(30);
      paths = requests.slice(from).map((r) => r.path);
      expect(paths.filter((path) => path === '/api/v1/catalog.json')).toHaveLength(1);
      expect(paths.some((path) => /^\/api\/v1\/products\/\d+$/.test(path))).toBe(false);
      expect(await nameOf(many[4].id)).toBe(`MUDOU EM LOTE ${run}`);
      expect((await pool.query('SELECT status FROM catalog_refresh_request WHERE product_id = $1', [many[5].id])).rows).toEqual([{ status: 'not_found' }]);
      items = before;
    } finally {
      await pool.end();
    }
  }, 60_000);

  it('salvar a chave da filial começa a cópia na hora, sem esperar a próxima hora', async () => {
    version += 1;
    service.startAfterKey = true;
    try {
      const before = requests.length;
      await admin('put', `/admin/catalog-keys/${CENTRO}`).send({ key: KEY_CENTRO }).expect(200);
      await service.afterKey;
      const copies = requests.slice(before).filter((r) => r.path === '/api/v1/catalog.json');
      expect(copies.length).toBeGreaterThanOrEqual(1);
      const status = (await admin('get', '/platform/catalog-sync').expect(200)).body as Json;
      expect(status.runs.find((r: Json) => r.status === 'updated')).toBeDefined();
    } finally {
      service.startAfterKey = false;
    }
  });

  it('vínculo na hora: o cadastro consulta só o código principal e vincula, pelo código de barras e com o usuário', async () => {
    // Item que nunca foi buscado aqui, com o código do produto novo e mais um que não conta.
    const [main, extra] = [gtin(), gtin()];
    items = [...items, { id: run + 62, name: `Vinculado na hora ${run}`, manufacturer: 'Teuto', barcodes: [{ code: main }], images: [], pending: false, active: true },
      { id: run + 63, name: `Segundo na hora ${run}`, barcodes: [{ code: extra }], images: [], pending: false, active: true }];
    version += 1;
    const before = requests.length;
    const productId = ((await admin('post', '/admin/products').send({ displayName: `Na hora ${run}`, barcode: main }).expect(201)).body as Json).id as string;
    expect((await admin('get', `/admin/products/${productId}`).expect(200)).body).toMatchObject({ catalog_name: `VINCULADO NA HORA ${run}` });
    const history = (await admin('get', `/admin/products/${productId}/catalog-history`).expect(200)).body as Json[];
    expect(history.find((event) => event.kind === 'linked')).toMatchObject({ source: 'barcode' });
    expect(history.find((event) => event.kind === 'linked')?.user_name).not.toBeNull();
    // Código que não é o principal: nem é consultado.
    const other = ((await admin('post', '/admin/products').send({ displayName: `Segundo na hora ${run}`, barcode: gtin() }).expect(201)).body as Json).id as string;
    await admin('post', `/admin/products/${other}/barcodes`).send({ code: extra }).expect(201);
    expect(((await admin('get', `/admin/products/${other}`).expect(200)).body as Json).catalog_product_id).toBeNull();
    expect(requests.slice(before).some((r) => r.path === `/api/v1/barcodes/${extra}`)).toBe(false);
    expect(requests.slice(before).some((r) => r.path === `/api/v1/barcodes/${main}`)).toBe(true);
  });

  it('vínculo automático: Catálogo fora do ar no cadastro, o produto salva e a rotina vincula pelo código principal', async () => {
    const [main, extra] = [gtin(), gtin()];
    items = [...items, { id: run + 60, name: `Vinculado sozinho ${run}`, manufacturer: 'Teuto', barcodes: [{ code: main }], images: [], pending: false, active: true },
      { id: run + 61, name: `Só pelo segundo código ${run}`, barcodes: [{ code: extra }], images: [], pending: false, active: true }];
    version += 1;
    expect(await service.sync('manual')).toBe('updated');
    // Lista igual lá, mas o produto é novo aqui: a lista vem inteira de novo.
    barcodeDown = true;
    let productId: string;
    try {
      productId = ((await admin('post', '/admin/products').send({ displayName: `Sem catálogo ${run}`, barcode: main }).expect(201)).body as Json).id as string;
    } finally {
      barcodeDown = false;
    }
    expect(((await admin('get', `/admin/products/${productId}`).expect(200)).body as Json).catalog_product_id).toBeNull();
    const other = ((await admin('post', '/admin/products').send({ displayName: `Segundo código ${run}`, barcode: gtin() }).expect(201)).body as Json).id as string;
    await admin('post', `/admin/products/${other}/barcodes`).send({ code: extra }).expect(201);
    const before = requests.length;
    expect(await service.sync('manual')).toBe('updated');
    expect(requests.slice(before).find((r) => r.path === '/api/v1/catalog.json')?.etag).toBeUndefined();
    const status = (await admin('get', '/platform/catalog-sync').expect(200)).body as Json;
    expect(status.runs[0].linked).toBeGreaterThanOrEqual(1);
    expect((await admin('get', `/admin/products/${productId}`).expect(200)).body).toMatchObject({ catalog_name: `VINCULADO SOZINHO ${run}` });
    // O segundo código de barras não vincula.
    expect(((await admin('get', `/admin/products/${other}`).expect(200)).body as Json).catalog_product_id).toBeNull();
    // Na auditoria do produto, o vínculo aparece pelo código de barras, sem usuário.
    const history = (await admin('get', `/admin/products/${productId}/catalog-history`).expect(200)).body as Json[];
    expect(history.find((event) => event.kind === 'linked')).toMatchObject({ source: 'barcode', user_name: null });
  });

  it('refazer vínculos: só a Plataforma; um cliente por vez, com o resultado e o registro', async () => {
    expect(codeOf(await admin('get', '/platform/catalog-sync/relinks', MANAGER).expect(403))).toBe('FA002');
    expect(codeOf(await admin('post', '/platform/catalog-sync/relink', MANAGER).send({ groupId: 'all' }).expect(403))).toBe('FA002');
    expect(codeOf(await admin('post', '/platform/catalog-sync/relink').send({ groupId: 'x' }))).toBe('FA005');
    // Cliente vazio só deste caso (o grupo de demonstração tem vínculos que os outros testes usam).
    const pool = new pg.Pool({
      host: process.env.DB_HOST ?? '127.0.0.1', port: Number(process.env.DB_PORT ?? 5432), user: 'farmaerp_migrator',
      password: process.env.FARMAERP_MIGRATOR_PASSWORD, database: process.env.DB_NAME,
    });
    let groupId: string;
    try {
      groupId = (await pool.query<{ id: string }>('INSERT INTO economic_group (name) VALUES ($1) RETURNING id', [`Refazer ${run}`])).rows[0].id;
    } finally {
      await pool.end();
    }
    const listed = (await admin('get', '/platform/catalog-sync/relinks').expect(200)).body as Json;
    expect(listed.groups.some((g: Json) => g.group_id === groupId)).toBe(true);
    expect(codeOf(await admin('post', '/platform/catalog-sync/relink').send({ groupId: '01900000-0000-7000-8000-000000000000' }).expect(404))).toBe('FA006');
    // Responde na hora e segue em segundo plano; a tela lê o andamento.
    const catalog = service;
    expect((await admin('post', '/platform/catalog-sync/relink').send({ groupId }).expect(202)).body).toEqual({ started: true });
    await catalog.lastRelink;
    const after = (await admin('get', '/platform/catalog-sync/relinks').expect(200)).body as Json;
    expect(after.runs[0]).toMatchObject({ group_name: `REFAZER ${run}`, unlinked: 0 });
    expect(after.progress).toMatchObject({ running: false, total: 1, failed: [] });
    expect(after.progress.results).toEqual([expect.objectContaining({ groupId, unlinked: 0, relinked: 0, withoutCatalog: 0 })]);
    // Falha (aqui, fora de uma requisição, sem usuário) aparece com o nome e o código.
    expect(catalog.relinkInBackground([{ id: '01900000-0000-7000-8000-000000000000', name: 'SEM CLIENTE' }])).toBe(true);
    expect(catalog.relinkInBackground([])).toBe(false);
    await catalog.lastRelink;
    expect(catalog.relinkProgress).toMatchObject({ running: false, failed: ['SEM CLIENTE (código FA002)'], results: [] });
  });

  it('"Atualizar agora" começa a verificação e responde na hora', async () => {
    version += 1;
    expect((await admin('post', '/platform/catalog-sync/run').expect(202)).body).toEqual({ started: true });
    for (let i = 0; i < 50; i += 1) {
      const status = (await admin('get', '/platform/catalog-sync').expect(200)).body as Json;
      const manual = status.runs.find((r: Json) => r.trigger === 'manual' && r.status !== 'running');
      if (manual && status.runs[0].status !== 'running' && manual.status === 'updated') return;
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    throw new Error('A verificação manual não terminou');
  });
});
