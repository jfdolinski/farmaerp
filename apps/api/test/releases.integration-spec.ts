// Versões do PDV pela API contra o banco real: envio do CI, liberação e download pelo terminal.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { createHash, generateKeyPairSync, randomBytes, randomInt, sign } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';
import { releaseMessage } from './../src/releases/release-signature.js';
import { challengeMessage, pairingProofMessage } from './../src/terminals/terminal-crypto.js';

const ADMIN_EMAIL = 'admin@farmaerp.test';
const OPERATOR_EMAIL = 'operador@farmaerp.test';
const DEV_PASSWORD = 'farmaerp-dev-123';
const BRANCH_CENTRO = '019a0000-0000-7000-8000-000000000005';
const UPLOAD_TOKEN = randomBytes(24).toString('hex');
const MAJOR = randomInt(1000, 9000);

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('versões do PDV contra o banco real', () => {
  let app: INestApplication<App>;
  let dir: string;
  let ip: string;
  let token: string;
  let terminalId: string;
  const sessions = new Map<string, string>();
  const releaseKeys = generateKeyPairSync('ed25519');
  const previous = { ...process.env };
  const server = () => app.getHttpServer();
  const as = (email: string, method: 'get' | 'post', path: string) =>
    request(server())[method](path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${sessions.get(email)}`);
  const asTerminal = (method: 'get' | 'post', path: string) =>
    request(server())[method](path).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${token}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;

  function signed(version: string, content: Buffer, overrides: Json = {}) {
    const sha256 = createHash('sha256').update(content).digest('hex');
    const manifest = { app: 'pdv', platform: 'windows', version, sha256, size: content.length };
    const signature = sign(null, releaseMessage(manifest), releaseKeys.privateKey).toString('base64');
    return { ...manifest, signature, fileName: `Suri-PDV-Setup-${version}.exe`, ...overrides };
  }
  const upload = (query: Json, content: Buffer, auth = UPLOAD_TOKEN) =>
    request(server()).post('/releases').query(query).set('X-Forwarded-For', ip).set('Authorization', `Bearer ${auth}`)
      .set('Content-Type', 'application/octet-stream').send(content);

  beforeAll(async () => {
    dir = mkdtempSync(join(tmpdir(), 'farmaerp-releases-'));
    process.env.RELEASES_DIR = dir;
    process.env.RELEASE_UPLOAD_TOKEN = UPLOAD_TOKEN;
    process.env.UPDATE_TEST_PUBLIC_KEY = releaseKeys.publicKey.export({ format: 'der', type: 'spki' }).subarray(-32).toString('base64');
    const destination = new Writable({ write(_chunk: Buffer, _encoding, callback) { callback(); } });
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger).useValue(new AppLogger(createPinoLogger(destination))).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    ip = `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
    for (const email of [ADMIN_EMAIL, OPERATOR_EMAIL]) {
      sessions.set(email, ((await request(server()).post('/auth/login').set('X-Forwarded-For', ip)
        .send({ email, password: DEV_PASSWORD }).expect(200)).body as Json).token as string);
    }
    // Terminal de verdade, como no PDV.
    const { publicKey, privateKey } = generateKeyPairSync('ed25519');
    const key = publicKey.export({ format: 'jwk' }).x!;
    const signText = (message: string) => sign(null, Buffer.from(message), privateKey).toString('base64url');
    const pairing = (await request(server()).post('/terminals/pairing/requests').set('X-Forwarded-For', ip).send({
      publicKey: key, signature: signText(pairingProofMessage(key)), platform: 'windows',
      deviceName: 'CAIXA-VERSOES', appVersion: '0.1.0', keyStorage: 'system',
    }).expect(201)).body as Json;
    terminalId = ((await as(ADMIN_EMAIL, 'post', `/admin/pairing/${pairing.code}/claim`).send({ branchId: BRANCH_CENTRO }).expect(201)).body as Json)
      .terminalId as string;
    await as(ADMIN_EMAIL, 'post', `/admin/terminals/${terminalId}/approve`).send({ name: `Caixa versões ${Date.now()}`, profile: 'cashier' }).expect(200);
    const challenge = ((await request(server()).post('/terminals/auth/challenge').set('X-Forwarded-For', ip)
      .send({ terminalId }).expect(200)).body as Json).challenge as string;
    token = ((await request(server()).post('/terminals/auth/token').set('X-Forwarded-For', ip)
      .send({ challenge, signature: signText(challengeMessage(challenge)) }).expect(200)).body as Json).accessToken as string;
  });

  afterAll(async () => {
    await app.close();
    rmSync(dir, { recursive: true, force: true });
    process.env = previous;
  });

  it('envio do CI: token, assinatura e resumo conferidos; versão repetida recusada', async () => {
    const version = `${MAJOR}.0.0`;
    const content = randomBytes(4096);
    const query = signed(version, content);
    expect(codeOf(await upload(query, content, 'token-errado').expect(403))).toBe('FA876');
    expect(codeOf(await upload({ ...query, version: `${version.split('.')[0]}.0.1` }, content).expect(422))).toBe('FA869');
    expect(codeOf(await upload(query, randomBytes(4096)).expect(422))).toBe('FA869');
    expect(codeOf(await upload({ ...query, fileName: '../fora.exe' }, content).expect(422))).toBe('FA869');
    const created = (await upload(query, content).expect(201)).body as Json;
    expect(created.id).toEqual(expect.any(String));
    expect(codeOf(await upload(query, content).expect(409))).toBe('FA874');
    const list = (await as(ADMIN_EMAIL, 'get', '/platform/releases').expect(200)).body as Json[];
    expect(list.find((r) => r.id === created.id)).toMatchObject({ app_version: version, status: 'test', size_bytes: '4096' });
    expect(codeOf(await as(OPERATOR_EMAIL, 'get', '/platform/releases').expect(403))).toBe('FA002');
    // Retirada, para não ser oferecida nos testes seguintes.
    await as(ADMIN_EMAIL, 'post', `/platform/releases/${created.id}/status`).send({ status: 'withdrawn' }).expect(200);
  });

  it('terminal de teste recebe, baixa por partes e informa; a rede só depois da liberação', async () => {
    const version = `${MAJOR}.1.0`;
    const content = randomBytes(10_000);
    const id = ((await upload(signed(version, content), content).expect(201)).body as Json).id as string;
    const check = async () => ((await asTerminal('get', `/terminals/updates?platform=windows&current=${MAJOR}.0.9`).expect(200)).body as Json);
    expect(codeOf(await asTerminal('get', '/terminals/updates?platform=mac&current=1.0.0').expect(422))).toBe('FA005');
    expect((await check()).release?.id).not.toBe(id);
    expect(codeOf(await asTerminal('get', `/terminals/updates/${id}/file`).expect(404))).toBe('FA875');

    expect(codeOf(await as(ADMIN_EMAIL, 'post', `/admin/terminals/${terminalId}/update-ring`).send({ ring: 'beta' }).expect(422))).toBe('FA878');
    await as(ADMIN_EMAIL, 'post', `/admin/terminals/${terminalId}/update-ring`).send({ ring: 'test' }).expect(200);
    const offered = await check();
    expect(offered).toMatchObject({ available: true, release: { id, version, size: 10_000 } });

    const whole = await asTerminal('get', `/terminals/updates/${id}/file`).buffer(true).parse((res, done) => {
      const parts: Buffer[] = [];
      res.on('data', (chunk: Buffer) => parts.push(chunk));
      res.on('end', () => done(null, Buffer.concat(parts)));
    }).expect(200);
    expect(Buffer.compare(whole.body as Buffer, content)).toBe(0);
    const part = await asTerminal('get', `/terminals/updates/${id}/file`).set('Range', 'bytes=9000-').buffer(true).parse((res, done) => {
      const parts: Buffer[] = [];
      res.on('data', (chunk: Buffer) => parts.push(chunk));
      res.on('end', () => done(null, Buffer.concat(parts)));
    }).expect(206);
    expect(Buffer.compare(part.body as Buffer, content.subarray(9000))).toBe(0);

    expect(codeOf(await asTerminal('post', `/terminals/updates/${id}/report`).send({ status: 'quebrou' }).expect(422))).toBe('FA005');
    await asTerminal('post', `/terminals/updates/${id}/report`).send({ status: 'applied' }).expect(200);
    const terminals = (await as(ADMIN_EMAIL, 'get', '/admin/terminals').expect(200)).body as Json[];
    expect(terminals.find((t) => t.id === terminalId)).toMatchObject({ update_ring: 'test', last_update_status: 'applied', last_update_version: version });

    expect(codeOf(await as(ADMIN_EMAIL, 'post', `/platform/releases/${id}/status`).send({ status: 'test' }).expect(409))).toBe('FA877');
    await as(ADMIN_EMAIL, 'post', `/platform/releases/${id}/status`).send({ status: 'withdrawn' }).expect(200);
    expect(codeOf(await asTerminal('get', `/terminals/updates/${id}/file`).expect(404))).toBe('FA875');
    await as(ADMIN_EMAIL, 'post', `/admin/terminals/${terminalId}/update-ring`).send({ ring: 'general' }).expect(200);
  });

  it('app do tablet: só com a plataforma certa; baixa sem login só depois de liberado', async () => {
    const version = `${MAJOR}.2.0`;
    const content = randomBytes(5000);
    const signedApk = (v: string, body: Buffer, platform = 'android') => {
      const manifest = { app: 'customer_display', platform, version: v, sha256: createHash('sha256').update(body).digest('hex'), size: body.length };
      const signature = sign(null, releaseMessage(manifest), releaseKeys.privateKey).toString('base64');
      return { ...manifest, signature, fileName: `suri-cliente-${v}.apk` };
    };
    const download = () => request(server()).get('/app-cliente').set('X-Forwarded-For', ip).buffer(true).parse((res, done) => {
      const parts: Buffer[] = [];
      res.on('data', (chunk: Buffer) => parts.push(chunk));
      res.on('end', () => done(null, Buffer.concat(parts)));
    });
    expect(codeOf(await upload(signedApk(version, content, 'windows'), content).expect(422))).toBe('FA869');
    expect(codeOf(await upload({ ...signedApk(version, content), app: 'constructor' }, content).expect(422))).toBe('FA869');
    const id = ((await upload(signedApk(version, content), content).expect(201)).body as Json).id as string;
    // Ainda não liberado: não sai.
    const before = await download();
    expect(Buffer.compare(before.body as Buffer, content)).not.toBe(0);
    await as(ADMIN_EMAIL, 'post', `/platform/releases/${id}/status`).send({ status: 'general' }).expect(200);
    const released = await download();
    expect(released.status).toBe(200);
    expect(released.headers['content-type']).toBe('application/vnd.android.package-archive');
    expect(Buffer.compare(released.body as Buffer, content)).toBe(0);
    const info = () => request(server()).get('/app-cliente/versao').set('X-Forwarded-For', ip);
    expect((await info().expect(200)).body).toEqual({
      version, size: content.length, sha256: createHash('sha256').update(content).digest('hex'),
    });
    // O PDV nunca recebe o app do tablet como atualização dele.
    const check = (await asTerminal('get', `/terminals/updates?platform=windows&current=${MAJOR}.1.9`).expect(200)).body as Json;
    expect(check.release?.id).not.toBe(id);
    // Retirado: deixa de sair; sem nenhum liberado, a página explica em português.
    await as(ADMIN_EMAIL, 'post', `/platform/releases/${id}/status`).send({ status: 'withdrawn' }).expect(200);
    const after = await download();
    expect(after.status).toBe(404);
    expect((after.body as Buffer).toString()).toContain('FA515');
    expect(codeOf(await info().expect(404))).toBe('FA515');
  });

  it('Suri Equipe: baixa sem login só depois de liberado', async () => {
    const version = `${MAJOR}.3.0`;
    const content = randomBytes(4000);
    const signedApk = (platform = 'android') => {
      const manifest = { app: 'staff', platform, version, sha256: createHash('sha256').update(content).digest('hex'), size: content.length };
      const signature = sign(null, releaseMessage(manifest), releaseKeys.privateKey).toString('base64');
      return { ...manifest, signature, fileName: `suri-equipe-${version}.apk` };
    };
    const download = () => request(server()).get('/app-equipe').set('X-Forwarded-For', ip).buffer(true).parse((res, done) => {
      const parts: Buffer[] = [];
      res.on('data', (chunk: Buffer) => parts.push(chunk));
      res.on('end', () => done(null, Buffer.concat(parts)));
    });
    const info = () => request(server()).get('/app-equipe/versao').set('X-Forwarded-For', ip);
    expect(codeOf(await upload(signedApk('windows'), content).expect(422))).toBe('FA869');
    const id = ((await upload(signedApk(), content).expect(201)).body as Json).id as string;
    const before = await download();
    expect(Buffer.compare(before.body as Buffer, content)).not.toBe(0);
    await as(ADMIN_EMAIL, 'post', `/platform/releases/${id}/status`).send({ status: 'general' }).expect(200);
    const released = await download();
    expect(released.status).toBe(200);
    expect(released.headers['content-type']).toBe('application/vnd.android.package-archive');
    expect(released.headers['content-disposition']).toContain('suri-equipe.apk');
    expect(Buffer.compare(released.body as Buffer, content)).toBe(0);
    expect((await info().expect(200)).body).toEqual({
      version, size: content.length, sha256: createHash('sha256').update(content).digest('hex'),
    });
    // O app do funcionário não sai pelo endereço do app do tablet.
    const tablet = await request(server()).get('/app-cliente/versao').set('X-Forwarded-For', ip);
    expect((tablet.body as Json).version).not.toBe(version);
    await as(ADMIN_EMAIL, 'post', `/platform/releases/${id}/status`).send({ status: 'withdrawn' }).expect(200);
    const after = await download();
    expect(after.status).toBe(404);
    expect((after.body as Buffer).toString()).toContain('FA560');
    expect(codeOf(await info().expect(404))).toBe('FA560');
  });

  it('PDV para Android: baixa sem login só depois de liberado, e o tablet recebe a atualização', async () => {
    const version = `${MAJOR}.5.0`;
    const content = randomBytes(3500);
    const manifest = { app: 'pdv', platform: 'android', version, sha256: createHash('sha256').update(content).digest('hex'), size: content.length };
    const signature = sign(null, releaseMessage(manifest), releaseKeys.privateKey).toString('base64');
    const id = ((await upload({ ...manifest, signature, fileName: `Suri-PDV-${version}.apk` }, content).expect(201)).body as Json).id as string;
    const info = () => request(server()).get('/pdv-android/versao').set('X-Forwarded-For', ip);
    expect((await info()).body).not.toMatchObject({ version });
    await as(ADMIN_EMAIL, 'post', `/platform/releases/${id}/status`).send({ status: 'general' }).expect(200);
    expect((await info().expect(200)).body).toEqual({ version, size: content.length, sha256: manifest.sha256 });
    const file = await request(server()).get('/pdv-android').set('X-Forwarded-For', ip).expect(200);
    expect(file.headers['content-type']).toBe('application/vnd.android.package-archive');
    expect(file.headers['content-disposition']).toContain('suri-pdv.apk');
    const check = async (platform: string) =>
      (await asTerminal('get', `/terminals/updates?platform=${platform}&current=${MAJOR}.4.9`).expect(200)).body as Json;
    expect((await check('android')).release).toMatchObject({ id, platform: 'android' });
    expect((await check('windows')).release?.id).not.toBe(id);
    await as(ADMIN_EMAIL, 'post', `/platform/releases/${id}/status`).send({ status: 'withdrawn' }).expect(200);
    expect(codeOf(await info().expect(404))).toBe('FA398');
  });

  it('Suri Contador: baixa sem login só depois de liberado', async () => {
    const version = `${MAJOR}.6.0`;
    const content = randomBytes(3600);
    const sha256 = createHash('sha256').update(content).digest('hex');
    const signedApk = (platform = 'android') => {
      const manifest = { app: 'door_counter', platform, version, sha256, size: content.length };
      const signature = sign(null, releaseMessage(manifest), releaseKeys.privateKey).toString('base64');
      return { ...manifest, signature, fileName: `suri-contador-${version}.apk` };
    };
    const info = () => request(server()).get('/suri-contador/versao').set('X-Forwarded-For', ip);
    expect(codeOf(await upload(signedApk('windows'), content).expect(422))).toBe('FA869');
    const id = ((await upload(signedApk(), content).expect(201)).body as Json).id as string;
    expect(codeOf(await info().expect(404))).toBe('FA471');
    await as(ADMIN_EMAIL, 'post', `/platform/releases/${id}/status`).send({ status: 'general' }).expect(200);
    expect((await info().expect(200)).body).toEqual({ version, size: content.length, sha256 });
    const file = await request(server()).get('/suri-contador').set('X-Forwarded-For', ip).expect(200);
    expect(file.headers['content-type']).toBe('application/vnd.android.package-archive');
    expect(file.headers['content-disposition']).toContain('suri-contador.apk');
    await as(ADMIN_EMAIL, 'post', `/platform/releases/${id}/status`).send({ status: 'withdrawn' }).expect(200);
    expect(codeOf(await info().expect(404))).toBe('FA471');
  });

  it('Suri Impressão: só Windows; baixa sem login depois de liberado e a versão traz a assinatura', async () => {
    const version = `${MAJOR}.4.0`;
    const content = randomBytes(3000);
    const sha256 = createHash('sha256').update(content).digest('hex');
    const signedExe = (platform = 'windows') => {
      const manifest = { app: 'print_server', platform, version, sha256, size: content.length };
      const signature = sign(null, releaseMessage(manifest), releaseKeys.privateKey).toString('base64');
      return { ...manifest, signature, fileName: `Suri-Impressao-Setup-${version}.exe` };
    };
    const download = () => request(server()).get('/suri-impressao').set('X-Forwarded-For', ip).buffer(true).parse((res, done) => {
      const parts: Buffer[] = [];
      res.on('data', (chunk: Buffer) => parts.push(chunk));
      res.on('end', () => done(null, Buffer.concat(parts)));
    });
    const info = () => request(server()).get('/suri-impressao/versao').set('X-Forwarded-For', ip);
    expect(codeOf(await upload(signedExe('android'), content).expect(422))).toBe('FA869');
    const exe = signedExe();
    const id = ((await upload(exe, content).expect(201)).body as Json).id as string;
    expect((await download()).status).toBe(404);
    await as(ADMIN_EMAIL, 'post', `/platform/releases/${id}/status`).send({ status: 'general' }).expect(200);
    const released = await download();
    expect(released.status).toBe(200);
    expect(released.headers['content-type']).toBe('application/octet-stream');
    expect(released.headers['content-disposition']).toContain('Suri-Impressao-Setup.exe');
    expect(Buffer.compare(released.body as Buffer, content)).toBe(0);
    expect((await info().expect(200)).body).toEqual({ version, size: content.length, sha256, signature: exe.signature });
    // O PDV nunca recebe o Suri Impressão como atualização dele.
    const check = (await asTerminal('get', `/terminals/updates?platform=windows&current=${MAJOR}.3.9`).expect(200)).body as Json;
    expect(check.release?.id).not.toBe(id);
    await as(ADMIN_EMAIL, 'post', `/platform/releases/${id}/status`).send({ status: 'withdrawn' }).expect(200);
    const after = await download();
    expect(after.status).toBe(404);
    expect((after.body as Buffer).toString()).toContain('FA337');
    expect(codeOf(await info().expect(404))).toBe('FA337');
  });

  it('instalador do PDV: a versão liberada mais nova, só para quem pode cadastrar terminal', async () => {
    const version = `9999.${MAJOR}.1`;
    const content = randomBytes(5000);
    const id = ((await upload(signed(version, content), content).expect(201)).body as Json).id as string;
    const info = (email = ADMIN_EMAIL) => as(email, 'get', '/admin/pdv-installer');
    const download = (email = ADMIN_EMAIL) => as(email, 'get', '/admin/pdv-installer/file');
    expect((await info().expect(200)).body.installer?.version).not.toBe(version);
    await as(ADMIN_EMAIL, 'post', `/platform/releases/${id}/status`).send({ status: 'general' }).expect(200);
    try {
      expect((await info().expect(200)).body).toEqual({ installer: { version, size: content.length } });
      const file = await download().buffer(true).parse((res, done) => {
        const parts: Buffer[] = [];
        res.on('data', (chunk: Buffer) => parts.push(chunk));
        res.on('end', () => done(null, Buffer.concat(parts)));
      }).expect(200);
      expect(Buffer.compare(file.body as Buffer, content)).toBe(0);
      expect(file.headers['content-disposition']).toBe(`attachment; filename="Suri-PDV-Setup-${version}.exe"`);
      expect(codeOf(await info(OPERATOR_EMAIL).expect(403))).toBe('FA002');
      expect(codeOf(await download(OPERATOR_EMAIL).expect(403))).toBe('FA002');
      await request(server()).get('/admin/pdv-installer/file').set('X-Forwarded-For', ip).expect(401);
      // Arquivo fora da pasta das versões: a tela não oferece e o download explica.
      rmSync(join(dir, 'pdv', 'windows', version), { recursive: true });
      expect((await info().expect(200)).body).toEqual({ installer: null });
      expect(codeOf(await download().expect(404))).toBe('FA875');
    } finally {
      await as(ADMIN_EMAIL, 'post', `/platform/releases/${id}/status`).send({ status: 'withdrawn' }).expect(200);
    }
  });

  it('sem o terminal autenticado, nada', async () => {
    await request(server()).get('/terminals/updates?platform=windows&current=1.0.0').set('X-Forwarded-For', ip).expect(401);
  });
});
