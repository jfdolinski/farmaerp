// Rotas de produtos contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomBytes, randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import {
  AppLogger,
  createPinoLogger,
} from './../src/observability/app-logger.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const SEED_PRODUCT = '019a0000-0000-7000-8000-000000000027';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any
type Method = 'get' | 'post' | 'patch';

function gtin(): string {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = base
    .split('')
    .reverse()
    .reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

const BRANCH_CENTRO = '019a0000-0000-7000-8000-000000000005';
const BRANCH_SUL = '019a0000-0000-7000-8000-000000000006';

describe('produtos contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();

  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: Method, path: string, email = ADMIN) =>
    request(app.getHttpServer())
      [method](path)
      .set('X-Forwarded-For', newIp())
      .set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const name = () => `Teste ${randomBytes(4).toString('hex')}`;
  const newProduct = async (extra: object = {}) =>
    (
      await call('post', '/admin/products')
        .send({ displayName: name(), barcode: gtin(), ...extra })
        .expect(201)
    ).body as { id: string };
  const detail = async (id: string, email = ADMIN) =>
    (await call('get', `/admin/products/${id}`, email).expect(200)).body as Json;

  beforeAll(async () => {
    const destination = new Writable({
      write(_chunk: Buffer, _encoding, callback) {
        callback();
      },
    });
    const moduleFixture = await Test.createTestingModule({
      imports: [AppModule],
    })
      .overrideProvider(AppLogger)
      .useValue(new AppLogger(createPinoLogger(destination)))
      .compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();

    for (const email of [ADMIN, MANAGER, OPERATOR]) {
      const response = await request(app.getHttpServer())
        .post('/auth/login')
        .set('X-Forwarded-For', newIp())
        .send({ email, password: PASSWORD })
        .expect(200);
      sessions.set(email, (response.body as Json).token as string);
    }
  });

  afterAll(async () => {
    await app.close();
  });

  describe('sem sessão', () => {
    it.each(['/admin/products', '/admin/catalog', '/admin/product-structure'])(
      '%s responde 401',
      async (path) => {
        await request(app.getHttpServer())
          .get(path)
          .set('X-Forwarded-For', newIp())
          .expect(401);
      },
    );
  });

  describe('cadastro', () => {
    it('cria, busca e abre o produto', async () => {
      const displayName = name();
      const barcode = gtin();
      const { id } = await newProduct({ displayName, barcode, fractionQuantity: 2.5, unit: 'fr' });

      const found = (await call('get', `/admin/products?q=${encodeURIComponent(displayName)}`).expect(200)).body as Json[];
      expect(found.map((row) => row.id)).toEqual([id]);

      const product = await detail(id);
      expect(product.display_name).toBe(displayName.toUpperCase());
      expect(Number(product.fraction_quantity)).toBe(2.5);
      expect(product.unit).toBe('FR');
      const wrong = await call('post', '/admin/products').send({ displayName: name(), barcode: gtin(), unit: 'XX' }).expect(422);
      expect((wrong.body as Json).code).toBe('FA766');
      // Vendido por peso: só no KG.
      expect(product.sold_by_weight).toBe(false);
      const weighed = await newProduct({ displayName: name(), barcode: gtin(), unit: 'KG', soldByWeight: true });
      expect((await detail(weighed.id)).sold_by_weight).toBe(true);
      const units = await call('post', '/admin/products').send({ displayName: name(), barcode: gtin(), soldByWeight: true }).expect(422);
      expect((units.body as Json).code).toBe('FA445');
      expect(product.barcodes).toHaveLength(1);
      expect(product.barcodes[0]).toMatchObject({ code: barcode, is_primary: true });
      expect(Number(product.barcodes[0].effective_fraction)).toBe(2.5);
    });

    it('tipo: revenda por padrão, escolhido no cadastro, filtro na busca e mantido na alteração sem o tipo', async () => {
      const resale = await newProduct();
      expect(await detail(resale.id)).toMatchObject({ kind: 'resale', kind_locked: false });
      const displayName = name();
      const gift = await newProduct({ displayName, kind: 'gift' });
      expect((await detail(gift.id)).kind).toBe('gift');
      const search = async (kind: string) =>
        ((await call('get', `/admin/products?q=${encodeURIComponent(displayName)}&tipo=${kind}`).expect(200)).body as Json[]).map((r) => r.id);
      expect(await search('gift')).toEqual([gift.id]);
      expect(await search('resale')).toEqual([]);
      expect(codeOf(await call('get', '/admin/products?tipo=outro').expect(422))).toBe('FA693');
      expect(codeOf(await call('post', '/admin/products').send({ displayName: name(), barcode: gtin(), kind: 'venda' }).expect(422))).toBe('FA693');
      // Sem o tipo na alteração, fica o atual; outro tipo antes da movimentação, muda.
      await call('patch', `/admin/products/${gift.id}`).send({ displayName }).expect(200);
      expect((await detail(gift.id)).kind).toBe('gift');
      await call('patch', `/admin/products/${gift.id}`).send({ displayName, kind: 'service' }).expect(200);
      expect((await detail(gift.id)).kind).toBe('service');
    });

    it('filtra pelo dia do cadastro e da atualização, e recusa dia inválido', async () => {
      const displayName = name();
      const { id } = await newProduct({ displayName });
      const path = `/admin/products?q=${encodeURIComponent(displayName)}`;
      const search = async (extra: string) => (await call('get', `${path}${extra}`).expect(200)).body as Json[];
      const [row] = await search('');
      const today = new Date(row.created_at as string).toLocaleDateString('sv-SE', { timeZone: 'America/Sao_Paulo' });
      const tomorrow = new Date(Date.parse(`${today}T00:00:00Z`) + 86_400_000).toISOString().slice(0, 10);
      for (const field of ['cadastro', 'atualizacao']) {
        expect((await search(`&${field}_de=${today}&${field}_ate=${tomorrow}`)).map((r) => r.id)).toEqual([id]);
        expect(await search(`&${field}_de=2100-01-01`)).toEqual([]);
        expect(await search(`&${field}_ate=2020-01-01`)).toEqual([]);
      }
      for (const wrong of ['2026-02-31', '21/12/2026', 'ontem']) {
        expect(codeOf(await call('get', `${path}&cadastro_de=${encodeURIComponent(wrong)}`).expect(422))).toBe('FA005');
      }
    });

    it('produto do Catálogo mostra os dados do Catálogo', async () => {
      const product = await detail(SEED_PRODUCT);
      expect(product.catalog_name).toContain('DIPIRONA');
      expect(product.catalog_manufacturer).toBe('LABORATÓRIO DEMONSTRAÇÃO');
      expect(product.ncm).toBe('30049099');
    });

    it('clona o produto do Catálogo sem os códigos de barras e sem o MS', async () => {
      const source = await detail(SEED_PRODUCT);
      const displayName = name();
      const result = (await call('post', `/admin/products/${SEED_PRODUCT}/clone`).send({ displayName }).expect(201)).body as Json;
      expect(result).toMatchObject({ barcodeInternal: true, pricesSkipped: false, rulesSkipped: false });
      const copy = await detail(result.id as string);
      expect(copy).toMatchObject({
        display_name: displayName.toUpperCase(),
        cloned_from_id: SEED_PRODUCT,
        cloned_from_name: source.display_name,
        ms_registration: null,
        ncm: source.ncm,
        catalog_manufacturer: source.catalog_manufacturer,
        unit: source.unit,
      });
      expect(String(copy.cloned_from_code)).toBe(String(source.code));
      expect(copy.catalog_product_id).not.toBe(source.catalog_product_id);
      expect(copy.catalog_state).toMatchObject({ mode: 'detached' });
      expect(copy.barcodes).toEqual([expect.objectContaining({ code: String(result.barcode), is_internal: true, is_primary: true })]);
      // Com o código de barras informado; vazio, nome grande ou outro tipo recusam antes do banco.
      const barcode = gtin();
      const withCode = (await call('post', `/admin/products/${SEED_PRODUCT}/clone`).send({ displayName: name(), barcode }).expect(201)).body as Json;
      expect(withCode).toMatchObject({ barcode, barcodeInternal: false });
      expect(codeOf(await call('post', `/admin/products/${SEED_PRODUCT}/clone`).send({}).expect(422))).toBe('FA005');
      expect(codeOf(await call('post', `/admin/products/${SEED_PRODUCT}/clone`).send({ displayName: 'x'.repeat(201) }).expect(422))).toBe('FA005');
      expect(codeOf(await call('post', '/admin/products/abc/clone').send({ displayName: 'X' }).expect(422))).toBe('FA005');
      // Quem não cadastra produto não clona; quem não vê, não acha.
      expect(codeOf(await call('post', `/admin/products/${SEED_PRODUCT}/clone`, MANAGER).send({ displayName: 'X' }).expect(403))).toBe('FA002');
      expect(codeOf(await call('post', `/admin/products/${SEED_PRODUCT}/clone`, OPERATOR).send({ displayName: 'X' }).expect(403))).toBe('FA002');
    });

    it('edita o produto', async () => {
      const { id } = await newProduct();
      const displayName = name();
      await call('patch', `/admin/products/${id}`)
        .send({ displayName, usesPmc: true, ownManufacturer: 'Marca' })
        .expect(200);
      expect(await detail(id)).toMatchObject({
        display_name: displayName.toUpperCase(),
        uses_pmc: true,
        own_manufacturer: 'MARCA',
      });
    });

    it.each([
      ['sem nome', { barcode: '7891000000001' }],
      ['sem código', { displayName: 'X' }],
      ['fracionamento em texto', { displayName: 'X', barcode: '1', fractionQuantity: 'abc' }],
      ['subcategoria inválida', { displayName: 'X', barcode: '1', categoryId: 'abc' }],
      ['canal fora do formato', { displayName: 'X', barcode: '1', usesPmc: 'sim' }],
    ])('recusa %s com FA005, antes do banco', async (_label, body) => {
      const response = await call('post', '/admin/products').send(body).expect(422);
      expect(codeOf(response)).toBe('FA005');
    });

    it('recusa dígito verificador errado com FA602', async () => {
      const response = await call('post', '/admin/products')
        .send({ displayName: name(), barcode: '7891000000000' })
        .expect(422);
      expect(codeOf(response)).toBe('FA602');
    });

    it('recusa código repetido com FA601, e nada fica gravado', async () => {
      const barcode = gtin();
      await newProduct({ barcode });
      const displayName = name();
      const response = await call('post', '/admin/products')
        .send({ displayName, barcode })
        .expect(409);
      expect(codeOf(response)).toBe('FA601');
      const found = (await call('get', `/admin/products?q=${encodeURIComponent(displayName)}`).expect(200)).body as Json[];
      expect(found).toEqual([]);
    });

    it('produto que não existe responde 404', async () => {
      const response = await call('get', '/admin/products/019a0000-0000-7000-8000-0000000fffff').expect(404);
      expect(codeOf(response)).toBe('FA006');
    });
  });

  describe('códigos de barras', () => {
    it('remover o principal é recusado ao confirmar, com FA603', async () => {
      const { id } = await newProduct();
      const [primary] = (await detail(id)).barcodes as Json[];
      const response = await call('post', `/admin/barcodes/${primary.id}/remove`).expect(422);
      expect(codeOf(response)).toBe('FA603');
      expect((await detail(id)).barcodes).toHaveLength(1);
    });

    it('adiciona, troca o principal e remove o antigo', async () => {
      const { id } = await newProduct();
      const [oldPrimary] = (await detail(id)).barcodes as Json[];
      const code = gtin();
      const added = (
        await call('post', `/admin/products/${id}/barcodes`).send({ code, fractionQuantity: 10 }).expect(201)
      ).body as { id: string };

      await call('post', `/admin/barcodes/${added.id}/primary`).expect(200);
      await call('post', `/admin/barcodes/${oldPrimary.id}/remove`).expect(200);

      const { barcodes } = await detail(id);
      expect(barcodes).toHaveLength(1);
      expect(barcodes[0]).toMatchObject({ code, is_primary: true });
      expect(Number(barcodes[0].effective_fraction)).toBe(10);
    });

    it('edita opções e canais', async () => {
      const { id } = await newProduct();
      const added = (
        await call('post', `/admin/products/${id}/barcodes`).send({ code: gtin() }).expect(201)
      ).body as { id: string };
      const channel = (
        await call('post', '/admin/sales-channels').send({ name: name() }).expect(201)
      ).body as { id: string };

      await call('patch', `/admin/barcodes/${added.id}`)
        .send({ scanEnabled: false, sendsToSupplier: false, channels: [channel.id] })
        .expect(200);

      const row = ((await detail(id)).barcodes as Json[]).find((item) => item.id === added.id) as Json;
      expect(row).toMatchObject({
        scan_enabled: false,
        sends_to_supplier: false,
        channels: [channel.id],
      });
    });

    it('desligar a leitura do principal é recusado com FA606', async () => {
      const { id } = await newProduct();
      const [primary] = (await detail(id)).barcodes as Json[];
      const response = await call('patch', `/admin/barcodes/${primary.id}`).send({ scanEnabled: false }).expect(422);
      expect(codeOf(response)).toBe('FA606');
    });
  });

  describe('Catálogo', () => {
    it('consulta e marca o que já está na loja', async () => {
      const rows = (await call('get', '/admin/catalog?q=dipirona').expect(200)).body as Json[];
      const seeded = rows.find((row) => row.name.includes('DIPIRONA')) as Json;
      expect(seeded.product_id).toBe(SEED_PRODUCT);
    });

    it('cadastrar item já vinculado é recusado com FA604', async () => {
      const row = ((await call('get', '/admin/catalog?q=dipirona').expect(200)).body as Json[]).find((item) => item.product_id) as Json;
      const response = await call('post', '/admin/products')
        .send({ displayName: name(), catalogProductId: row.id, barcode: gtin() })
        .expect(409);
      expect(codeOf(response)).toBe('FA604');
    });

    it('a consulta longa demais é recusada', async () => {
      const response = await call('get', `/admin/catalog?q=${'x'.repeat(201)}`).expect(422);
      expect(codeOf(response)).toBe('FA005');
    });
  });

  describe('auditoria do Catálogo', () => {
    const PARACETAMOL_EAN = '7890000000031';
    const history = async (id: string, email = ADMIN) =>
      (await call('get', `/admin/products/${id}/catalog-history`, email).expect(200)).body as Json[];
    const paracetamol = async () =>
      ((await call('get', `/admin/catalog?q=${PARACETAMOL_EAN}`).expect(200)).body as Json[])[0];

    it('busca automática, vínculo pelo código de barras e desvínculo ficam no histórico', async () => {
      const { id } = await newProduct();
      const item = await paracetamol();
      const rows = (await call('get', `/admin/catalog?q=${PARACETAMOL_EAN}&productId=${id}&kind=lookup`).expect(200))
        .body as Json[];
      expect(rows.map((row) => row.id)).toEqual([item.id]);
      await call('patch', `/admin/products/${id}`)
        .send({ displayName: name(), catalogProductId: item.id, catalogSource: 'barcode' })
        .expect(200);
      await call('get', `/admin/catalog?q=paracetamol&productId=${id}`).expect(200);
      await call('patch', `/admin/products/${id}`).send({ displayName: name() }).expect(200);

      const events = await history(id);
      expect(events.map((row) => [row.kind, row.source, row.query])).toEqual([
        ['unlinked', 'manual', null],
        ['search', null, 'paracetamol'],
        ['linked', 'barcode', null],
        ['lookup', null, PARACETAMOL_EAN],
      ]);
      expect(events[1].result_count).toBeGreaterThan(0);
      expect(events[3].result_count).toBe(1);
      expect(events[2]).toMatchObject({ catalog_name: item.name, user_name: expect.any(String) });
      expect(events[0].previous_catalog_name).toBe(item.name);
      // O Gerente também vê a auditoria.
      expect(await history(id, MANAGER)).toHaveLength(4);
    });

    it('cadastro novo guarda a busca que levou ao item', async () => {
      const item = await paracetamol();
      const { id } = await newProduct({
        catalogProductId: item.id,
        catalogSource: 'barcode',
        catalogLookup: { kind: 'lookup', query: PARACETAMOL_EAN, resultCount: 1 },
      });
      // Libera o item do Catálogo para os outros testes.
      await call('patch', `/admin/products/${id}`).send({ displayName: name() }).expect(200);
      expect((await history(id)).map((row) => [row.kind, row.source])).toEqual([
        ['unlinked', 'manual'],
        ['linked', 'barcode'],
        ['lookup', null],
      ]);
    });

    it('dados de auditoria inválidos são recusados com FA005', async () => {
      const { id } = await newProduct();
      for (const response of [
        await call('patch', `/admin/products/${id}`).send({ displayName: name(), catalogSource: 'import' }),
        await call('post', '/admin/products').send({ displayName: name(), barcode: gtin(), catalogLookup: { kind: 'x', query: 'a', resultCount: 1 } }),
        await call('post', '/admin/products').send({ displayName: name(), barcode: gtin(), catalogLookup: { kind: 'search', query: 'a', resultCount: -1 } }),
        await call('get', `/admin/catalog?q=a&productId=${id}&kind=outro`),
      ]) {
        expect(response.status).toBe(422);
        expect(codeOf(response)).toBe('FA005');
      }
      expect(await history(id)).toEqual([]);
    });

    it('quem não cadastra produtos não registra busca na tela do produto', async () => {
      const response = await call('get', `/admin/catalog?q=dipirona&productId=${SEED_PRODUCT}`, OPERATOR).expect(403);
      expect(codeOf(response)).toBe('FA002');
    });
  });

  describe('estrutura', () => {
    it('cria os três níveis, renomeia e exclui', async () => {
      const create = async (parentId?: string) =>
        ((await call('post', '/admin/product-categories').send({ parentId, name: name() }).expect(201)).body as { id: string }).id;
      const department = await create();
      const category = await create(department);
      const leaf = await create(category);

      const newName = name();
      await call('patch', `/admin/product-categories/${leaf}`).send({ name: newName }).expect(200);
      const { categories, units } = (await call('get', '/admin/product-structure').expect(200)).body as { categories: Json[]; units: Json[] };
      expect(units).toContainEqual({ code: 'KG', name: 'Quilograma', fractional: true });
      expect(categories.find((row) => row.id === leaf)).toMatchObject({ name: newName.toUpperCase(), level: 3, parent_id: category });

      // Intervalo de alteração de preço: grava, tira e recusa pela metade, invertido ou sem permissão.
      const range = `/admin/product-categories/${department}/price-range`;
      await call('patch', range).send({ min: -2.5, max: 0.1 }).expect(200);
      const ranged = (await call('get', '/admin/product-structure').expect(200)).body as { categories: Json[] };
      expect(ranged.categories.find((row) => row.id === department)).toMatchObject({ price_change_min: -2.5, price_change_max: 0.1 });
      for (const body of [{ min: 1 }, { min: 2, max: 1 }]) expect(codeOf(await call('patch', range).send(body).expect(422))).toBe('FA414');
      expect(codeOf(await call('patch', range).send({ min: '1', max: 2 }).expect(422))).toBe('FA005');
      expect(codeOf(await call('patch', range, MANAGER).send({ min: 1, max: 2 }).expect(403))).toBe('FA002');
      await call('patch', range).send({}).expect(200);

      const blocked = await call('post', `/admin/product-categories/${department}/delete`).expect(409);
      expect(codeOf(blocked)).toBe('FA105');
      await call('post', `/admin/product-categories/${leaf}/delete`).expect(200);
    });

    it('grupo: cria, renomeia e não exclui em uso', async () => {
      const group = (await call('post', '/admin/product-groups').send({ kind: 'pricing', name: name() }).expect(201)).body as { id: string };
      await call('patch', `/admin/product-groups/${group.id}`).send({ name: name() }).expect(200);
      await newProduct({ pricingGroupId: group.id });
      const blocked = await call('post', `/admin/product-groups/${group.id}/delete`).expect(409);
      expect(codeOf(blocked)).toBe('FA105');
    });

    it('grupo de compra: exige o responsável e vai para o produto', async () => {
      const structure = async () => (await call('get', '/admin/product-structure').expect(200)).body as { groups: Json[]; people: Json[]; responsibles: Json[] };
      const [person] = (await structure()).people;
      expect(Object.keys(person).sort()).toEqual(['id', 'name']);
      expect(codeOf(await call('post', '/admin/product-groups').send({ kind: 'purchase', name: name() }).expect(422))).toBe('FA413');
      const group = (await call('post', '/admin/product-groups').send({ kind: 'purchase', name: name(), responsibleUserId: person.id }).expect(201)).body as { id: string };
      expect((await structure()).responsibles).toContainEqual({ groupId: group.id, userId: person.id, name: person.name, active: true });
      const newName = name();
      await call('patch', `/admin/product-groups/${group.id}`).send({ name: newName, responsibleUserId: person.id }).expect(200);
      expect(codeOf(await call('patch', `/admin/product-groups/${group.id}`).send({ name: newName, responsibleUserId: null }).expect(422))).toBe('FA413');
      expect((await structure()).groups).toContainEqual({ id: group.id, kind: 'purchase', name: newName.toUpperCase() });
      await newProduct({ purchaseGroupId: group.id });
      expect(codeOf(await call('post', `/admin/product-groups/${group.id}/delete`).expect(409))).toBe('FA105');
    });

    it('canal: cria, renomeia e exclui', async () => {
      const channel = (await call('post', '/admin/sales-channels').send({ name: name() }).expect(201)).body as { id: string };
      await call('patch', `/admin/sales-channels/${channel.id}`).send({ name: name() }).expect(200);
      await call('post', `/admin/sales-channels/${channel.id}/delete`).expect(200);
    });
  });

  describe('preço', () => {
    const gridRow = async (id: string, branch: string) =>
      ((await detail(id)).grid as Json[]).find((row) => row.branch_id === branch) as Json;

    it('preço de todas, preço próprio e o fim dele aparecem na grade e no histórico', async () => {
      const { id } = await newProduct();
      await call('post', `/admin/products/${id}/prices`).send({ price: 10.5 }).expect(201);
      await call('post', `/admin/products/${id}/prices`).send({ branchId: BRANCH_SUL, price: 9, reason: 'Ação local' }).expect(201);
      expect(Number((await gridRow(id, BRANCH_SUL)).effective_price)).toBe(9);
      expect(Number((await gridRow(id, BRANCH_CENTRO)).effective_price)).toBe(10.5);

      await call('post', `/admin/products/${id}/prices`).send({ branchId: BRANCH_SUL, price: null }).expect(201);
      expect(Number((await gridRow(id, BRANCH_SUL)).effective_price)).toBe(10.5);

      const { prices } = await detail(id);
      expect(prices).toHaveLength(3);
      expect(prices[1]).toMatchObject({ reason: 'AÇÃO LOCAL', author: 'ADMINISTRADOR' });
    });

    it('linha da aba Preços: na loja referência muda todas; em outra filial, só ela; valor inválido recusa', async () => {
      const { id } = await newProduct();
      const save = (body: Json) => call('post', `/admin/products/${id}/price-row`).send(body);
      await save({ branchId: BRANCH_CENTRO, price: 20, cost: 10, margin: 50 }).expect(201);
      expect(Number((await gridRow(id, BRANCH_SUL)).effective_price)).toBe(20);
      await save({ branchId: BRANCH_SUL, price: 25, reason: 'Só aqui' }).expect(201);
      const { body: pricing } = await call('get', `/admin/products/${id}/pricing`).expect(200);
      const at = (branch: string) => ((pricing as Json).branches as Json[]).find((row) => row.branch_id === branch);
      expect(pricing).toMatchObject({ reference_branch_id: BRANCH_CENTRO });
      expect(at(BRANCH_CENTRO)).toMatchObject({ margin_percent: 50, reference_cost: 10 });
      expect(at(BRANCH_SUL)).toMatchObject({ margin_percent: 60, reference_cost: 10 });
      expect(Number((await gridRow(id, BRANCH_CENTRO)).effective_price)).toBe(20);
      for (const body of [{ branchId: 'x', price: 1 }, { branchId: BRANCH_SUL }, { branchId: BRANCH_SUL, price: 'a' }, { branchId: BRANCH_SUL, cost: 1.1234567 }]) {
        expect(codeOf(await save(body).expect(422))).toBe('FA005');
      }
      expect(codeOf(await save({ branchId: BRANCH_SUL, price: null }).expect(422))).toBe('FA613');
    });

    it('histórico de preços numa lista só, com antes e depois e filtro de data', async () => {
      const { id } = await newProduct();
      await call('post', `/admin/products/${id}/prices`).send({ price: 10 }).expect(201);
      await call('post', `/admin/products/${id}/prices`).send({ price: 12, reason: 'Reajuste' }).expect(201);
      await call('post', `/admin/products/${id}/pricing`).send({ margin: 30, cost: 5 }).expect(201);
      await call('post', `/admin/products/${id}/pmc`).send({ state: 'SP', value: 15 }).expect(201);
      const rows = (await call('get', `/admin/products/${id}/price-history`).expect(200)).body as Json[];
      expect(rows.map((row) => String(row.kind)).sort((x, y) => x.localeCompare(y))).toEqual(['margin', 'pmc', 'price', 'price', 'reference_cost']);
      expect(rows.find((row) => row.kind === 'price' && row.origin === 'REAJUSTE')).toMatchObject({
        place: 'Todas as filiais', before_value: '10.00', after_value: '12.00', author: 'ADMINISTRADOR',
      });
      expect((await call('get', `/admin/products/${id}/price-history?desde=2999-01-01`).expect(200)).body).toEqual([]);
      expect(((await call('get', `/admin/products/${id}/price-history?desde=ontem`).expect(422)).body as Json).code).toBe('FA005');
      expect(((await call('get', `/admin/products/${id}/price-history?desde=2026-02-31`).expect(422)).body as Json).code).toBe('FA005');
    });

    it.each([
      ['três decimais', { price: 1.234 }],
      ['texto', { price: 'abc' }],
      ['muito alto', { price: 99999999999 }],
      ['sem preço', {}],
    ])('recusa %s com FA005, antes do banco', async (_label, body) => {
      const { id } = await newProduct();
      const response = await call('post', `/admin/products/${id}/prices`).send(body).expect(422);
      expect(codeOf(response)).toBe('FA005');
    });

    it('com a flag, bloqueia acima do PMC e só avisa quando o PMC cai depois', async () => {
      const { id } = await newProduct({ usesPmc: true });
      await call('post', `/admin/products/${id}/pmc`).send({ state: 'SP', value: 10 }).expect(201);
      const blocked = await call('post', `/admin/products/${id}/prices`).send({ price: 11 }).expect(422);
      expect(codeOf(blocked)).toBe('FA610');

      await call('post', `/admin/products/${id}/prices`).send({ price: 10 }).expect(201);
      await call('post', `/admin/products/${id}/pmc`).send({ state: 'SP', value: 8 }).expect(201);
      expect(await gridRow(id, BRANCH_CENTRO)).toMatchObject({ above_pmc: true });
    });

    it('"Respeita PMC" muda pelas telas de preço: liga, bloqueia acima do PMC, desliga e libera', async () => {
      const { id } = await newProduct();
      await call('post', `/admin/products/${id}/pmc`).send({ state: 'SP', value: 10 }).expect(201);
      const on = await call('post', `/admin/products/${id}/uses-pmc`).send({ usesPmc: true }).expect(200);
      expect(on.body).toEqual({ changed: true });
      expect((await detail(id)).uses_pmc).toBe(true);
      const blocked = await call('post', `/admin/products/${id}/prices`).send({ price: 11 }).expect(422);
      expect(codeOf(blocked)).toBe('FA610');
      await call('post', `/admin/products/${id}/uses-pmc`).send({ usesPmc: false }).expect(200);
      await call('post', `/admin/products/${id}/prices`).send({ price: 11 }).expect(201);

      const invalid = await call('post', `/admin/products/${id}/uses-pmc`).send({ usesPmc: 'sim' }).expect(422);
      expect(codeOf(invalid)).toBe('FA005');
      const denied = await call('post', `/admin/products/${id}/uses-pmc`, OPERATOR).send({ usesPmc: true }).expect(403);
      expect(codeOf(denied)).toBe('FA002');
    });

    it('Gerente não altera preço', async () => {
      const response = await call('post', `/admin/products/${SEED_PRODUCT}/prices`, MANAGER)
        .send({ branchId: BRANCH_CENTRO, price: 1 })
        .expect(403);
      expect(codeOf(response)).toBe('FA002');
    });
  });

  describe('status e reativação', () => {
    const statusOf = async (id: string, branch: string) =>
      (((await detail(id)).grid as Json[]).find((row) => row.branch_id === branch) as Json).status as string;
    const inactivate = (id: string) =>
      call('post', `/admin/products/${id}/status`)
        .send({ branchIds: [BRANCH_CENTRO, BRANCH_SUL], status: 'inactive', reason: 'Saiu do mix' })
        .expect(200);

    it('ação em massa muda as filiais marcadas e registra', async () => {
      const { id } = await newProduct();
      await call('post', `/admin/products/${id}/status`)
        .send({ branchIds: [BRANCH_CENTRO, BRANCH_SUL], status: 'blocked', reason: 'Falta' })
        .expect(200);
      expect(await statusOf(id, BRANCH_SUL)).toBe('blocked');
      const { status_events: events } = await detail(id);
      expect(events).toHaveLength(2);
      expect(events[0]).toMatchObject({ new_status: 'blocked', reason: 'Falta', author: 'ADMINISTRADOR' });
    });

    it('a rede muda quem segue a rede, e "network" faz a filial voltar a seguir', async () => {
      const { id } = await newProduct();
      await call('post', `/admin/products/${id}/status`)
        .send({ branchIds: [BRANCH_CENTRO], status: 'on_order', reason: 'Só por encomenda' })
        .expect(200);
      await call('post', `/admin/products/${id}/status`)
        .send({ network: true, status: 'blocked', reason: 'Falta na rede' })
        .expect(200);
      const product = await detail(id);
      expect(product.network_status).toBe('blocked');
      const rowOf = (branch: string) => (product.grid as Json[]).find((row) => row.branch_id === branch) as Json;
      expect(rowOf(BRANCH_CENTRO)).toMatchObject({ status: 'on_order', follows_network: false });
      expect(rowOf(BRANCH_SUL)).toMatchObject({ status: 'blocked', follows_network: true });
      expect((product.status_events as Json[])[0]).toMatchObject({ network: true, branch_name: null, new_status: 'blocked' });

      await call('post', `/admin/products/${id}/status`)
        .send({ branchIds: [BRANCH_CENTRO], status: 'network', reason: 'Volta ao padrão' })
        .expect(200);
      expect(await statusOf(id, BRANCH_CENTRO)).toBe('blocked');
    });

    it('sem filial é recusado', async () => {
      const { id } = await newProduct();
      const response = await call('post', `/admin/products/${id}/status`)
        .send({ branchIds: [], status: 'blocked', reason: 'Falta' })
        .expect(422);
      expect(codeOf(response)).toBe('FA005');
    });

    it('sem motivo é recusado com FA302', async () => {
      const { id } = await newProduct();
      const response = await call('post', `/admin/products/${id}/status`)
        .send({ branchIds: [BRANCH_CENTRO], status: 'blocked' })
        .expect(422);
      expect(codeOf(response)).toBe('FA302');
    });

    it('inativo some da busca e volta com o filtro', async () => {
      const displayName = name();
      const { id } = await newProduct({ displayName });
      await inactivate(id);
      const path = `/admin/products?q=${encodeURIComponent(displayName)}`;
      expect((await call('get', path).expect(200)).body).toEqual([]);
      const found = (await call('get', `${path}&inativos=1`).expect(200)).body as Json[];
      expect(found[0]).toMatchObject({ id, all_inactive: true });
    });

    it('senha errada não reativa, e o status continua inativo', async () => {
      const { id } = await newProduct();
      await inactivate(id);
      const response = await call('post', `/admin/products/${id}/reactivate`)
        .send({ branchIds: [BRANCH_CENTRO], status: 'active', reason: 'Voltou', password: 'senha-errada-123' })
        .expect(422);
      expect(codeOf(response)).toBe('FA409');
      expect(await statusOf(id, BRANCH_CENTRO)).toBe('inactive');
    });

    it('sem senha é recusado', async () => {
      const { id } = await newProduct();
      await inactivate(id);
      const response = await call('post', `/admin/products/${id}/reactivate`)
        .send({ branchIds: [BRANCH_CENTRO], status: 'active', reason: 'Voltou' })
        .expect(422);
      expect(codeOf(response)).toBe('FA005');
    });

    it('com a senha certa reativa', async () => {
      const { id } = await newProduct();
      await inactivate(id);
      await call('post', `/admin/products/${id}/reactivate`)
        .send({ branchIds: [BRANCH_CENTRO], status: 'active', reason: 'Voltou', password: PASSWORD })
        .expect(200);
      expect(await statusOf(id, BRANCH_CENTRO)).toBe('active');
      expect(await statusOf(id, BRANCH_SUL)).toBe('inactive');
    });

    it('a senha certa não supre a falta de permissão', async () => {
      const { id } = await newProduct();
      await inactivate(id);
      const response = await call('post', `/admin/products/${id}/reactivate`, MANAGER)
        .send({ branchIds: [BRANCH_CENTRO], status: 'active', reason: 'Voltou', password: PASSWORD })
        .expect(403);
      expect(codeOf(response)).toBe('FA002');
    });

    it('a senha nunca volta nas respostas', async () => {
      const { id } = await newProduct();
      await inactivate(id);
      const response = await call('post', `/admin/products/${id}/reactivate`)
        .send({ branchIds: [BRANCH_CENTRO], status: 'active', reason: 'Voltou', password: 'senha-errada-123' });
      expect(JSON.stringify(response.body)).not.toContain('senha-errada-123');
    });
  });

  describe('estado da filial', () => {
    it('a lista de filiais traz o estado, e Gerente não altera', async () => {
      const branches = (await call('get', '/admin/branches').expect(200)).body as Json[];
      expect(branches.find((row) => row.id === BRANCH_CENTRO)).toMatchObject({ state: 'SP' });
      const response = await call('post', `/admin/branches/${BRANCH_CENTRO}/location`, MANAGER)
        .send({ state: 'RJ' })
        .expect(403);
      expect(codeOf(response)).toBe('FA002');
    });

    it('recusa estado inválido', async () => {
      const response = await call('post', `/admin/branches/${BRANCH_CENTRO}/location`)
        .send({ state: 'ZZ' })
        .expect(422);
      expect(codeOf(response)).toBe('FA617');
    });
  });

  describe('permissões', () => {
    it('Gerente vê, mas não altera', async () => {
      const rows = (await call('get', '/admin/products', MANAGER).expect(200)).body as Json[];
      expect(rows.map((row) => row.id)).toContain(SEED_PRODUCT);
      await detail(SEED_PRODUCT, MANAGER);

      const writes: [Method, string, object][] = [
        ['post', '/admin/products', { displayName: name(), barcode: gtin() }],
        ['patch', `/admin/products/${SEED_PRODUCT}`, { displayName: 'X' }],
        ['post', `/admin/products/${SEED_PRODUCT}/barcodes`, { code: gtin() }],
        ['post', '/admin/product-categories', { name: name() }],
        ['post', '/admin/product-groups', { kind: 'pricing', name: name() }],
        ['post', '/admin/sales-channels', { name: name() }],
      ];
      for (const [method, path, body] of writes) {
        const response = await call(method, path, MANAGER).send(body);
        expect([path, response.status, codeOf(response)]).toEqual([path, 403, 'FA002']);
      }
    });

    it('Operador não vê produtos nem a estrutura', async () => {
      const rows = (await call('get', '/admin/products', OPERATOR).expect(200)).body as Json[];
      expect(rows).toEqual([]);
      const response = await call('get', `/admin/products/${SEED_PRODUCT}`, OPERATOR).expect(404);
      expect(codeOf(response)).toBe('FA006');
      const structure = (await call('get', '/admin/product-structure', OPERATOR).expect(200)).body as Json;
      // As unidades de medida são uma lista fixa, a mesma para todos.
      expect(structure).toMatchObject({ categories: [], groups: [], channels: [] });
      expect(structure.units).toHaveLength(16);
    });
  });
});
