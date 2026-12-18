// Rotas das etiquetas contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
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

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any
type Method = 'get' | 'post' | 'patch' | 'put';

describe('etiquetas contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const logLines: string[] = [];

  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: Method, path: string, email = ADMIN) =>
    request(app.getHttpServer())
      [method](path)
      .set('X-Forwarded-For', newIp())
      .set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  beforeAll(async () => {
    const destination = new Writable({
      write(chunk: Buffer, _encoding, callback) {
        logLines.push(chunk.toString());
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

  const sheet = (overrides: Json = {}) => ({
    name: `Etiqueta ${randomInt(1e9)}`, pageWidth: 210, pageHeight: 297, marginTop: 8.8, marginLeft: 7.2, columns: 3, rows: 11,
    labelWidth: 63.5, labelHeight: 25.4, gapX: 2.5, gapY: 0, elements: [], ...overrides,
  });
  const png = () => Buffer.concat([Buffer.from('89504e470d0a1a0a', 'hex'), Buffer.alloc(60, 1), Buffer.from(String(randomInt(1e12)))]);
  const sendImage = (content: Buffer, type = 'image/png', email = ADMIN, name = 'Logo da loja') =>
    call('put', `/admin/label-images?name=${encodeURIComponent(name)}`, email).set('Content-Type', type).send(content);

  it('sem sessão, responde 401', async () => {
    await request(app.getHttpServer()).get('/admin/label-templates').set('X-Forwarded-For', newIp()).expect(401);
  });

  it('modelos: cria, lista, altera e recusa o que o banco recusa', async () => {
    const list = async (email = ADMIN) => (await call('get', '/admin/label-templates', email).expect(200)).body as Json;
    expect(await list()).toMatchObject({ can_manage: true, fields: expect.arrayContaining(['product.name', 'discount.price']) });

    const data = sheet({
      elements: [
        { type: 'field', field: 'product.name', x: 2, y: 2, w: 59.5, h: 8, fontSize: 8, bold: true },
        { type: 'barcode', x: 2, y: 11, w: 27, h: 12 },
      ],
      // Campo que o cadastro não conhece não chega ao banco.
      economicGroupId: 'x',
    });
    const created = (await call('post', '/admin/label-templates').send(data).expect(201)).body as Json;
    const find = async (email = ADMIN) => ((await list(email)).templates as Json[]).find((t) => t.id === created.id);
    expect(await find()).toMatchObject({ name: data.name.toUpperCase(), columns: 3, rows: 11, label_width: 63.5, is_active: true });
    expect((await find())?.elements).toHaveLength(2);

    await call('put', `/admin/label-templates/${created.id as string}`).send({ ...data, isActive: false, elements: [] }).expect(200);
    expect(await find()).toMatchObject({ is_active: false, elements: [] });

    expect(codeOf(await call('post', '/admin/label-templates').send(sheet({ name: data.name })).expect(409))).toBe('FA353');
    expect(codeOf(await call('post', '/admin/label-templates').send(sheet({ columns: 4 })).expect(422))).toBe('FA354');
    expect(codeOf(await call('post', '/admin/label-templates').send(sheet({ elements: [{ type: 'text', x: 0, y: 0, w: 5, h: 5 }] })).expect(422))).toBe('FA352');
    expect(codeOf(await call('post', '/admin/label-templates').send([]).expect(422))).toBe('FA005');
    expect(codeOf(await call('put', '/admin/label-templates/x').send(data).expect(422))).toBe('FA005');
    expect(codeOf(await call('put', '/admin/label-templates/019a0000-0000-7000-8000-00000000ffff').send(data).expect(404))).toBe('FA006');

    // O Gerente vê os modelos (para imprimir) e não altera; o Operador de caixa nem vê.
    expect(await list(MANAGER)).toMatchObject({ can_manage: false });
    expect(await find(MANAGER)).toBeDefined();
    expect(codeOf(await call('post', '/admin/label-templates', MANAGER).send(sheet()).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/admin/label-templates', OPERATOR).expect(403))).toBe('FA002');
  });

  it('imagens: envia em binário, devolve com ETag e usa na etiqueta', async () => {
    const content = png();
    const image = (await sendImage(content).expect(200)).body as Json;
    expect(image).toMatchObject({ id: expect.any(String), name: 'LOGO DA LOJA', sha256: expect.stringMatching(/^[0-9a-f]{64}$/) });
    // A mesma imagem de novo é a mesma linha.
    expect(((await sendImage(content, 'image/png', ADMIN, 'Outro').expect(200)).body as Json).id).toBe(image.id);

    const fetched = await call('get', `/admin/label-images/${image.id as string}`).buffer(true).parse((res, done) => {
      const chunks: Buffer[] = [];
      res.on('data', (chunk: Buffer) => chunks.push(chunk));
      res.on('end', () => done(null, Buffer.concat(chunks)));
    }).expect(200);
    expect(fetched.headers['content-type']).toContain('image/png');
    expect(fetched.headers.etag).toBe(`"${image.sha256 as string}"`);
    expect(Buffer.compare(fetched.body as Buffer, content)).toBe(0);
    await call('get', `/admin/label-images/${image.id as string}`).set('If-None-Match', `"${image.sha256 as string}"`).expect(304);
    // O Gerente também recebe a imagem, para a impressão.
    await call('get', `/admin/label-images/${image.id as string}`, MANAGER).expect(200);
    expect(codeOf(await call('get', `/admin/label-images/${image.id as string}`, OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/admin/label-images/019a0000-0000-7000-8000-00000000ffff').expect(404))).toBe('FA006');

    expect(codeOf(await sendImage(content, 'image/gif').expect(422))).toBe('FA355');
    expect(codeOf(await sendImage(Buffer.alloc(10, 1)).expect(422))).toBe('FA355');
    expect(codeOf(await sendImage(Buffer.alloc(1024 * 1024 + 1, 1)).expect(422))).toBe('FA355');
    expect(codeOf(await sendImage(png(), 'image/jpeg').expect(422))).toBe('FA355');
    expect(codeOf(await sendImage(png(), 'image/png', MANAGER).expect(403))).toBe('FA002');

    const created = (await call('post', '/admin/label-templates')
      .send(sheet({ elements: [{ type: 'image', imageId: image.id, x: 1, y: 1, w: 15, h: 15 }] }))
      .expect(201)).body as Json;
    const all = (await call('get', '/admin/label-templates').expect(200)).body as Json;
    expect((all.templates as Json[]).find((t) => t.id === created.id)?.elements).toEqual([{ type: 'image', imageId: image.id, x: 1, y: 1, w: 15, h: 15 }]);
    expect((all.images as Json[]).some((item) => item.id === image.id)).toBe(true);
  });

  it('o log não recebe o conteúdo das imagens nem o nome do arquivo', () => {
    const log = logLines.join('');
    expect(log).not.toContain('Logo da loja');
  });

  it('emissão: filiais, produtos pelo filtro, registro e histórico', async () => {
    const branches = (await call('get', '/admin/label-branches').expect(200)).body as Json[];
    expect(branches.length).toBeGreaterThan(0);
    const branchId = branches[0].id as string;
    expect(Array.isArray((await call('get', `/admin/label-invoices?branchId=${branchId}`).expect(200)).body)).toBe(true);
    expect(codeOf(await call('get', '/admin/label-invoices').expect(422))).toBe('FA005');

    // Os produtos do seed têm preço lançado agora: o filtro de preços alterados os traz.
    const pulled = (await call('post', '/admin/label-products').send({ branchId, source: 'price_changed', lixo: 1 }).expect(200)).body as Json;
    expect(pulled.truncated).toBe(false);
    expect((pulled.items as Json[]).length).toBeGreaterThan(0);
    const item = (pulled.items as Json[])[0];
    expect(item).toMatchObject({ product_id: expect.any(String), name: expect.any(String) });
    expect(item.data).toMatchObject({ 'product.name': item.name, 'product.price': expect.any(Number) });
    const byName = (await call('post', '/admin/label-products').send({ branchId, source: 'search', query: item.name }).expect(200)).body as Json;
    expect((byName.items as Json[]).map((i) => i.product_id)).toContain(item.product_id);

    expect(codeOf(await call('post', '/admin/label-products').send({ branchId, source: 'tudo' }).expect(422))).toBe('FA356');
    expect(codeOf(await call('post', '/admin/label-products').send({ source: 'discount' }).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/label-products', OPERATOR).send({ branchId, source: 'discount' }).expect(403))).toBe('FA002');

    const template = (await call('post', '/admin/label-templates').send(sheet()).expect(201)).body as Json;
    const items = [{ productId: item.product_id, quantity: 2 }];
    const printed = (await call('post', '/admin/label-prints').send({ branchId, templateId: template.id, items }).expect(201)).body as Json;
    const history = (await call('get', `/admin/label-prints?branchId=${branchId}`).expect(200)).body as Json[];
    expect(history.find((h) => h.id === printed.id)).toMatchObject({ label_count: 2, product_count: 1 });
    // O Gerente também emite; o Operador de caixa não.
    await call('post', '/admin/label-prints', MANAGER).send({ branchId, templateId: template.id, items }).expect(201);
    expect(codeOf(await call('post', '/admin/label-prints', OPERATOR).send({ branchId, templateId: template.id, items }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', '/admin/label-prints').send({ branchId, templateId: template.id, items: [] }).expect(422))).toBe('FA357');
    expect(codeOf(await call('post', '/admin/label-prints').send({ branchId, templateId: template.id }).expect(422))).toBe('FA357');
    expect(codeOf(await call('get', '/admin/label-prints', OPERATOR).expect(403))).toBe('FA002');
    // Nada do nome dos produtos vai para o log.
    expect(logLines.join('')).not.toContain(item.name as string);
  });
});
