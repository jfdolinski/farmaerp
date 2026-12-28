// Download automático e ciência contra o banco real e um servidor falso da Sefaz (HTTPS com
// certificado de cliente). Nenhum teste fala com a Sefaz de verdade.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { generateKeyPairSync, randomInt } from 'node:crypto';
import { createServer, Server } from 'node:https';
import { AddressInfo } from 'node:net';
import { TLSSocket } from 'node:tls';
import { gzipSync } from 'node:zlib';
import forge from 'node-forge';
import pg from 'pg';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { DfeService } from './../src/sefaz/dfe.service.js';
import { buildPfx } from './fiscal-pfx.js';
import { buildNfe, testCnpj, testGtin } from './nfe-fixture.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const CENTRO_CNPJ = '11222333000181';
const PFX_PASSWORD = 'senha-do-pfx-do-download';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

/** Certificado do servidor falso, para localhost; o próprio certificado serve de certificadora. */
function serverCertificate() {
  const { privateKey, publicKey } = generateKeyPairSync('rsa', {
    modulusLength: 2048,
    publicKeyEncoding: { type: 'spki', format: 'pem' },
    privateKeyEncoding: { type: 'pkcs8', format: 'pem' },
  });
  const cert = forge.pki.createCertificate();
  cert.publicKey = forge.pki.publicKeyFromPem(publicKey);
  cert.serialNumber = '05';
  cert.validity.notBefore = new Date(Date.now() - 86_400_000);
  cert.validity.notAfter = new Date(Date.now() + 86_400_000);
  const attrs = [{ name: 'commonName', value: 'localhost' }];
  cert.setSubject(attrs);
  cert.setIssuer(attrs);
  cert.setExtensions([
    { name: 'basicConstraints', cA: true },
    { name: 'subjectAltName', altNames: [{ type: 2, value: 'localhost' }, { type: 7, ip: '127.0.0.1' }] },
  ]);
  cert.sign(forge.pki.privateKeyFromPem(privateKey), forge.md.sha256.create());
  return { key: privateKey, cert: forge.pki.certificateToPem(cert) };
}

const zip = (xml: string) => gzipSync(Buffer.from(xml, 'utf8')).toString('base64');
const digestOf = (xml: string) => /<DigestValue>([^<]+)<\/DigestValue>/.exec(xml)?.[1] ?? '';
const nsu = (value: number) => String(value).padStart(15, '0');
const summaryOf = (nfe: { key: string; xml: string; emitterCnpj: string }, situation = 1, issuedAt = '2026-11-20T10:00:00-03:00') =>
  `<resNFe xmlns="http://www.portalfiscal.inf.br/nfe" versao="1.01"><chNFe>${nfe.key}</chNFe><CNPJ>${nfe.emitterCnpj}</CNPJ>` +
  `<xNome>DISTRIBUIDORA BAIXADA LTDA</xNome><IE>110042490114</IE><dhEmi>${issuedAt}</dhEmi><tpNF>1</tpNF>` +
  `<vNF>21.00</vNF><digVal>${digestOf(nfe.xml)}</digVal><dhRecbto>2026-11-20T10:00:05-03:00</dhRecbto>` +
  `<nProt>135260000000001</nProt><cSitNFe>${situation}</cSitNFe></resNFe>`;
const cancellation = (key: string) =>
  `<resEvento xmlns="http://www.portalfiscal.inf.br/nfe" versao="1.01"><cOrgao>35</cOrgao><CNPJ>11444777000161</CNPJ><chNFe>${key}</chNFe>` +
  `<dhEvento>2026-11-21T10:00:00-03:00</dhEvento><tpEvento>110111</tpEvento><nSeqEvento>1</nSeqEvento><xEvento>Cancelamento</xEvento>` +
  `<dhRecbto>2026-11-21T10:00:01-03:00</dhRecbto><nProt>135260000000009</nProt></resEvento>`;
const distribution = (status: string, last: number, max: number, docs: [number, string, string][] = []) =>
  `<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope"><soap:Body><nfeDistDFeInteresseResponse xmlns="http://www.portalfiscal.inf.br/nfe/wsdl/NFeDistribuicaoDFe">` +
  `<nfeDistDFeInteresseResult><retDistDFeInt xmlns="http://www.portalfiscal.inf.br/nfe" versao="1.01"><tpAmb>2</tpAmb><cStat>${status}</cStat>` +
  `<xMotivo>${status === '137' ? 'Nenhum documento localizado' : 'Documento localizado'}</xMotivo><ultNSU>${nsu(last)}</ultNSU><maxNSU>${nsu(max)}</maxNSU>` +
  // Como a Sefaz manda: o esquema vem com a extensão .xsd.
  (docs.length ? `<loteDistDFeInt>${docs.map(([n, schema, xml]) => `<docZip NSU="${nsu(n)}" schema="${schema}.xsd">${zip(xml)}</docZip>`).join('')}</loteDistDFeInt>` : '') +
  `</retDistDFeInt></nfeDistDFeInteresseResult></nfeDistDFeInteresseResponse></soap:Body></soap:Envelope>`;
const eventResponse = (status: string, motive: string) =>
  `<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope"><soap:Body><nfeResultMsg xmlns="http://www.portalfiscal.inf.br/nfe/wsdl/NFeRecepcaoEvento4">` +
  `<retEnvEvento xmlns="http://www.portalfiscal.inf.br/nfe" versao="1.00"><cStat>128</cStat><retEvento versao="1.00"><infEvento>` +
  `<cStat>${status}</cStat><xMotivo>${motive}</xMotivo><nProt>891260000000001</nProt></infEvento></retEvento></retEnvEvento></nfeResultMsg></soap:Body></soap:Envelope>`;

describe('download automático contra o banco real e a Sefaz falsa', () => {
  let app: INestApplication<App>;
  let sefaz: Server;
  const sessions = new Map<string, string>();
  const received: { path: string; body: string; clientCertificate: boolean }[] = [];
  /** Resposta da Sefaz falsa para cada pedido; muda conforme o teste. */
  let respond: (path: string, body: string) => { status: number; body: string } = () => ({ status: 500, body: '' });

  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post', path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', newIp()).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const importXml = (xml: string) =>
    call('post', '/admin/purchase-invoices').set('Content-Type', 'application/xml').send(xml).expect(201).then((r) => (r.body as Json).id as string);
  const invoice = (id: string) => call('get', `/admin/purchase-invoices/${id}`).expect(200).then((r) => r.body as Json);
  /** Passa a espera da Sefaz: a filial volta para a fila agora (ligar de novo não adianta a busca). */
  const requeue = async () => {
    const db = new pg.Client({
      host: process.env.DB_HOST ?? '127.0.0.1', port: Number(process.env.DB_PORT ?? 5432),
      user: 'farmaerp_migrator', password: process.env.FARMAERP_MIGRATOR_PASSWORD, database: process.env.DB_NAME,
    });
    await db.connect();
    try {
      await db.query('UPDATE branch_dfe_sync SET next_run_at = now() WHERE branch_id = $1', [CENTRO]);
    } finally {
      await db.end();
    }
  };
  const status = () => call('get', '/admin/dfe/status').expect(200).then((r) => (r.body as Json[]).find((row) => row.branch_id === CENTRO) as Json);

  // Notas do teste: A chega como resumo e pede ciência; B chega completa; C foi importada à mão e
  // é cancelada; D foi importada à mão e é confirmada pela consulta da chave.
  const noteA = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `A-${randomInt(1e9)}` }] });
  const noteB = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `B-${randomInt(1e9)}` }] });
  const noteC = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `C-${randomInt(1e9)}` }] });
  const noteD = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `D-${randomInt(1e9)}` }] });
  let invoiceC: string;
  let invoiceD: string;

  beforeAll(async () => {
    const tls = serverCertificate();
    sefaz = createServer({ key: tls.key, cert: tls.cert, requestCert: true, rejectUnauthorized: false }, (req, res) => {
      const chunks: Buffer[] = [];
      req.on('data', (chunk: Buffer) => chunks.push(chunk));
      req.on('end', () => {
        const body = Buffer.concat(chunks).toString('utf8');
        const clientCertificate = Object.keys((req.socket as TLSSocket).getPeerCertificate()).length > 0;
        received.push({ path: req.url ?? '', body, clientCertificate });
        const answer = clientCertificate ? respond(req.url ?? '', body) : { status: 403, body: '' };
        res.writeHead(answer.status, { 'Content-Type': 'application/soap+xml; charset=utf-8' });
        res.end(answer.body);
      });
    });
    await new Promise<void>((resolve) => sefaz.listen(0, '127.0.0.1', resolve));
    const { port } = sefaz.address() as AddressInfo;
    process.env.SEFAZ_DIST_URL = `https://localhost:${port}/dist`;
    process.env.SEFAZ_EVENT_URL = `https://localhost:${port}/event`;
    // A rodada completa também busca NFS-e: nada pode sair para o ADN de verdade.
    process.env.SEFAZ_ADN_URL = `https://localhost:${port}/adn`;
    process.env.SEFAZ_TEST_CA = tls.cert;

    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, OPERATOR]) {
      const response = await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', newIp())
        .send({ email, password: PASSWORD }).expect(200);
      sessions.set(email, (response.body as Json).token as string);
    }
    await call('post', `/admin/fiscal/branches/${CENTRO}/certificate`)
      .send({ file: buildPfx({ password: PFX_PASSWORD }).toString('base64'), password: PFX_PASSWORD }).expect(201);
    invoiceC = await importXml(noteC.xml);
    invoiceD = await importXml(noteD.xml);
  });

  afterAll(async () => {
    await call('post', `/admin/branches/${CENTRO}/dfe`).send({ enabled: false });
    await app.close();
    await new Promise((resolve) => sefaz.close(resolve));
    delete process.env.SEFAZ_DIST_URL;
    delete process.env.SEFAZ_EVENT_URL;
    delete process.env.SEFAZ_ADN_URL;
    delete process.env.SEFAZ_TEST_CA;
  });

  it('só quem cuida do fiscal liga o download', async () => {
    expect(codeOf(await call('post', `/admin/branches/${CENTRO}/dfe`, OPERATOR).send({ enabled: true }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', `/admin/branches/${CENTRO}/dfe`).send({ enabled: 'sim' }).expect(422))).toBe('FA005');
    await call('post', `/admin/branches/${CENTRO}/dfe`).send({ enabled: true }).expect(200);
    expect(await status()).toMatchObject({ enabled: true, has_certificate: true, last_run_at: null });
  });

  it('baixa por NSU, página por página, e espera a hora pedida pela Sefaz', async () => {
    respond = (path, body) => {
      if (body.includes('<ultNSU>000000000000000</ultNSU>')) {
        return { status: 200, body: distribution('138', 2, 3, [[1, 'resNFe_v1.01', summaryOf(noteA)], [2, 'procNFe_v4.00', noteB.xml]]) };
      }
      if (body.includes('<ultNSU>000000000000002</ultNSU>')) {
        return { status: 200, body: distribution('138', 3, 3, [[3, 'resEvento_v1.01', cancellation(noteC.key)]]) };
      }
      return { status: 200, body: distribution('137', 3, 3) };
    };
    received.length = 0;
    const dfe = app.get(DfeService);
    await dfe.syncBranches();
    const pages = received.filter((r) => r.path === '/dist');
    expect(pages).toHaveLength(2);
    expect(pages.every((r) => r.clientCertificate)).toBe(true);
    expect(pages[0].body).toContain(`<tpAmb>2</tpAmb><cUFAutor>35</cUFAutor><CNPJ>${CENTRO_CNPJ}</CNPJ>`);

    const summaries = (await call('get', '/admin/purchase-summaries').expect(200)).body as Json[];
    expect(summaries.find((s) => s.access_key === noteA.key)).toMatchObject({ emitter_name: 'DISTRIBUIDORA BAIXADA LTDA', total: '21.00', awareness_at: null, can_manage: true });
    const list = (await call('get', '/admin/purchase-invoices').expect(200)).body as Json[];
    expect(list.find((row) => row.access_key === noteB.key)).toMatchObject({ source: 'download', confirmation: 'confirmed', status: 'review' });
    expect(await invoice(invoiceC)).toMatchObject({ status: 'cancelled' });
    expect(await status()).toMatchObject({ last_status: '138', last_error: null });

    // Ainda não deu a hora: a rodada seguinte não chama a Sefaz.
    received.length = 0;
    await dfe.syncBranches();
    expect(received).toEqual([]);
  });

  it('a ciência sai assinada; a consulta pela chave traz o XML e confirma a importada à mão', async () => {
    const summary = ((await call('get', '/admin/purchase-summaries').expect(200)).body as Json[]).find((s) => s.access_key === noteA.key) as Json;
    expect(codeOf(await call('post', `/admin/purchase-summaries/${summary.id as string}/awareness`, OPERATOR).expect(403))).toBe('FA002');

    // Tirar da lista e trazer de volta: com motivo, só quem cuida das compras, sem falar com a Sefaz.
    received.length = 0;
    const listed = async () => ((await call('get', '/admin/purchase-summaries').expect(200)).body as Json[]).find((s) => s.id === summary.id);
    const ids = [summary.id];
    expect(codeOf(await call('post', '/admin/purchase-summaries/dismiss', OPERATOR).send({ ids, reason: 'Fora do prazo' }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', '/admin/purchase-summaries/dismiss').send({ ids }).expect(422))).toBe('FA302');
    await call('post', '/admin/purchase-summaries/dismiss').send({ ids: [], reason: 'Fora do prazo' }).expect(422);
    expect((await call('post', '/admin/purchase-summaries/dismiss').send({ ids, reason: 'Fora do prazo' }).expect(200)).body).toEqual({ changed: 1 });
    expect(await listed()).toMatchObject({ dismissed: true, dismiss_reason: 'Fora do prazo' });
    expect((await call('post', '/admin/purchase-summaries/restore').send({ ids }).expect(200)).body).toEqual({ changed: 1 });
    expect(await listed()).toMatchObject({ dismissed: false });
    expect(received).toEqual([]);

    respond = (path) => (path === '/event' ? { status: 200, body: eventResponse('650', 'Evento para NF-e cancelada') } : { status: 500, body: '' });
    expect(codeOf(await call('post', `/admin/purchase-summaries/${summary.id as string}/awareness`).expect(422))).toBe('FA945');
    respond = () => ({ status: 500, body: 'erro' });
    expect(codeOf(await call('post', `/admin/purchase-summaries/${summary.id as string}/awareness`).expect(503))).toBe('FA944');

    received.length = 0;
    respond = (path) => (path === '/event' ? { status: 200, body: eventResponse('135', 'Evento registrado e vinculado a NF-e') } : { status: 500, body: '' });
    expect((await call('post', `/admin/purchase-summaries/${summary.id as string}/awareness`).expect(200)).body).toEqual({ protocol: '891260000000001' });
    expect(received[0].body).toContain(`<infEvento Id="ID210210${noteA.key}01"><cOrgao>91</cOrgao><tpAmb>2</tpAmb><CNPJ>${CENTRO_CNPJ}</CNPJ>`);
    expect(received[0].body).toContain('<SignatureValue>');
    expect(codeOf(await call('post', `/admin/purchase-summaries/${summary.id as string}/awareness`).expect(409))).toBe('FA946');

    respond = (_path, body) => {
      if (body.includes(`<chNFe>${noteA.key}</chNFe>`)) return { status: 200, body: distribution('138', 0, 0, [[10, 'procNFe_v4.00', noteA.xml]]) };
      if (body.includes(`<chNFe>${noteD.key}</chNFe>`)) return { status: 200, body: distribution('138', 0, 0, [[11, 'resNFe_v1.01', summaryOf(noteD)]]) };
      return { status: 200, body: distribution('137', 0, 0) };
    };
    received.length = 0;
    await app.get(DfeService).runQueries();
    // Outras notas pendentes da filial, de outros testes, também são consultadas.
    expect(received.map((r) => /<chNFe>([0-9]{44})<\/chNFe>/.exec(r.body)?.[1])).toEqual(expect.arrayContaining([noteA.key, noteD.key]));
    const list = (await call('get', '/admin/purchase-invoices').expect(200)).body as Json[];
    expect(list.find((row) => row.access_key === noteA.key)).toMatchObject({ source: 'download', confirmation: 'confirmed' });
    expect(await invoice(invoiceD)).toMatchObject({ confirmation: 'confirmed', source: 'manual' });
    expect(((await call('get', '/admin/purchase-summaries').expect(200)).body as Json[]).some((s) => s.access_key === noteA.key)).toBe(false);
  });

  it('busca pela chave: ciência, consulta, nota pela chave e recusas', async () => {
    const keyRequests = () => call('get', `/admin/purchase-key-requests?branch=${CENTRO}`).expect(200).then((r) => r.body as Json[]);
    const ask = (accessKey: unknown, email = ADMIN) => call('post', '/admin/purchase-key-requests', email).send({ branchId: CENTRO, accessKey });
    expect(codeOf(await ask('123').expect(422))).toBe('FA646');
    expect(codeOf(await ask(42).expect(422))).toBe('FA646');
    expect(codeOf(await call('post', '/admin/purchase-key-requests').send({ branchId: 'x', accessKey: noteA.key }).expect(422))).toBe('FA005');
    expect(codeOf(await ask(testCnpj(), OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await ask(noteB.key).expect(409))).toBe('FA929');

    // E: a Sefaz só devolve o resumo; F: o XML completo; G: a ciência é recusada; H: nota de fora da rede;
    // I: o resumo diz que a nota foi cancelada; M: só vem um evento; N: o XML completo vem corrompido.
    const noteE = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `E-${randomInt(1e9)}` }] });
    const noteF = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `F-${randomInt(1e9)}` }] });
    const noteG = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `G-${randomInt(1e9)}` }] });
    const noteH = buildNfe({ destCnpj: testCnpj(), emitterCnpj: testCnpj(), items: [{ code: `H-${randomInt(1e9)}` }] });
    const noteI = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `I-${randomInt(1e9)}` }] });
    const noteM = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `M-${randomInt(1e9)}` }] });
    const noteN = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `N-${randomInt(1e9)}` }] });
    const ids: Record<string, string> = {};
    for (const [name, note] of Object.entries({ E: noteE, F: noteF, G: noteG, H: noteH, I: noteI, M: noteM, N: noteN })) {
      // Chave como vem no DANFE, em blocos de 4.
      ids[name] = ((await ask(note.key.replace(/(.{4})/g, '$1 ').trim()).expect(200)).body as Json).id as string;
    }
    expect(((await ask(noteE.key).expect(200)).body as Json).id).toBe(ids.E);

    respond = (path, body) => {
      if (path === '/event') {
        return body.includes(noteG.key)
          ? { status: 200, body: eventResponse('217', 'Rejeição: NF-e não consta na base de dados da SEFAZ') }
          : { status: 200, body: eventResponse('135', 'Evento registrado e vinculado a NF-e') };
      }
      if (body.includes(`<chNFe>${noteE.key}</chNFe>`)) return { status: 200, body: distribution('138', 0, 0, [[20, 'resNFe_v1.01', summaryOf(noteE)]]) };
      if (body.includes(`<chNFe>${noteF.key}</chNFe>`)) return { status: 200, body: distribution('138', 0, 0, [[21, 'procNFe_v4.00', noteF.xml]]) };
      if (body.includes(`<chNFe>${noteH.key}</chNFe>`)) return { status: 200, body: distribution('138', 0, 0, [[22, 'procNFe_v4.00', noteH.xml]]) };
      if (body.includes(`<chNFe>${noteI.key}</chNFe>`)) return { status: 200, body: distribution('138', 0, 0, [[23, 'resNFe_v1.01', summaryOf(noteI, 3)]]) };
      if (body.includes(`<chNFe>${noteM.key}</chNFe>`)) return { status: 200, body: distribution('138', 0, 0, [[24, 'resEvento_v1.01', cancellation(noteM.key).replace('110111', '210210')]]) };
      if (body.includes(`<chNFe>${noteN.key}</chNFe>`)) {
        // O docZip da nota completa não é um gzip: o sistema não abre.
        return { status: 200, body: distribution('138', 0, 0, [[25, 'procNFe_v4.00', noteN.xml]]).replace(/(<docZip NSU="000000000000025"[^>]*>)[^<]+/, '$1bm90YS1xdWVicmFkYQ==') };
      }
      return { status: 200, body: distribution('137', 0, 0) };
    };
    received.length = 0;
    await app.get(DfeService).runKeyRequests();
    const events = received.filter((r) => r.path === '/event');
    expect(events).toHaveLength(7);
    expect(events.every((r) => r.clientCertificate && r.body.includes('<SignatureValue>'))).toBe(true);
    const keyOf = (body: string) => /<chNFe>([0-9]{44})<\/chNFe>/.exec(body)?.[1];
    expect(new Set(events.map((r) => keyOf(r.body)))).toEqual(new Set([noteE.key, noteF.key, noteG.key, noteH.key, noteI.key, noteM.key, noteN.key]));
    // A recusada na ciência não chega a ser consultada.
    const queried = received.filter((r) => r.path === '/dist').map((r) => keyOf(r.body));
    expect(queried).toHaveLength(6);
    expect(new Set(queried)).toEqual(new Set([noteE.key, noteF.key, noteH.key, noteI.key, noteM.key, noteN.key]));

    const rows = await keyRequests();
    const byId = (id: string) => rows.find((r) => r.id === id) as Json;
    expect(byId(ids.E)).toMatchObject({
      status: 'pending', attempts: 1, awareness_at: expect.any(String), access_key: noteE.key, requested_by_name: expect.any(String), message: 'A Sefaz já tem a nota, mas ainda não liberou o XML completo.',
    });
    expect(byId(ids.I)).toMatchObject({ status: 'failed', message: 'A Sefaz informa que esta nota foi cancelada ou denegada.' });
    // Só evento: continua buscando e a tela diz o que veio. XML que não abre: a busca para com o motivo real.
    expect(byId(ids.M)).toMatchObject({ status: 'pending', attempts: 1, message: 'A Sefaz devolveu só eventos da nota, sem o XML completo.' });
    expect(byId(ids.N)).toMatchObject({ status: 'failed', message: 'A Sefaz enviou o XML da nota, mas o sistema não conseguiu abrir o arquivo.' });
    expect(byId(ids.F)).toMatchObject({ status: 'done', invoice_id: expect.any(String), message: null });
    expect(byId(ids.G)).toMatchObject({ status: 'failed', message: 'Rejeição: NF-e não consta na base de dados da SEFAZ' });
    expect(byId(ids.H)).toMatchObject({ status: 'failed', message: 'Esta nota não é de uma filial da rede.', invoice_id: null });
    expect(await invoice(byId(ids.F).invoice_id as string)).toMatchObject({ source: 'key', confirmation: 'confirmed', status: 'review' });
    // O resumo de E já aparece com a ciência dada pela busca.
    const summaryE = ((await call('get', '/admin/purchase-summaries').expect(200)).body as Json[]).find((r) => r.access_key === noteE.key);
    expect(summaryE).toMatchObject({ awareness_at: expect.any(String) });

    // Antes de 2 minutos, a busca que espera não sai de novo.
    received.length = 0;
    await app.get(DfeService).runKeyRequests();
    expect(received).toEqual([]);

    // A consulta automática do XML (nota com ciência que ainda não chegou) guarda a resposta da Sefaz.
    const summaryOfE = async () => ((await call('get', '/admin/purchase-summaries').expect(200)).body as Json[]).find((r) => r.access_key === noteE.key);
    expect(await summaryOfE()).toMatchObject({ last_query_message: null });
    await app.get(DfeService).runQueries();
    expect(received.some((r) => r.path === '/dist' && r.body.includes(noteE.key))).toBe(true);
    expect(await summaryOfE()).toMatchObject({
      last_query_at: expect.any(String), last_query_message: 'A Sefaz já tem a nota, mas ainda não liberou o XML completo.',
    });
  });

  it('ciência automática: a rotina dá a ciência do resumo novo e o XML chega sem clique', async () => {
    expect(codeOf(await call('post', `/admin/branches/${CENTRO}/dfe-awareness`, OPERATOR).send({ enabled: true }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', `/admin/branches/${CENTRO}/dfe-awareness`).send({ enabled: 1 }).expect(422))).toBe('FA005');
    await call('post', `/admin/branches/${CENTRO}/dfe-awareness`).send({ enabled: true }).expect(200);
    expect(await status()).toMatchObject({ auto_awareness: true, sefaz_environment: 2 });

    // J chega como resumo de ontem; K também, mas a Sefaz recusa a ciência.
    const yesterday = new Date(Date.now() - 86_400_000).toISOString();
    const noteJ = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `J-${randomInt(1e9)}` }] });
    const noteK = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `K-${randomInt(1e9)}` }] });
    // L: o serviço de eventos da Sefaz responde com erro.
    const noteL = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), items: [{ code: `L-${randomInt(1e9)}` }] });
    await call('post', `/admin/branches/${CENTRO}/dfe`).send({ enabled: false }).expect(200);
    await call('post', `/admin/branches/${CENTRO}/dfe`).send({ enabled: true }).expect(200);
    // Ligar de novo não fura a espera de uma hora da Sefaz.
    received.length = 0;
    await app.get(DfeService).syncBranches();
    expect(received).toEqual([]);
    await requeue();
    respond = (path, body) => {
      if (path === '/event') {
        if (body.includes(noteL.key)) return { status: 503, body: 'fora do ar' };
        return body.includes(noteK.key)
          ? { status: 200, body: eventResponse('596', 'Rejeição: Evento apresentado fora do prazo') }
          : { status: 200, body: eventResponse('135', 'Evento registrado e vinculado a NF-e') };
      }
      if (path !== '/dist') return { status: 500, body: '' };
      if (body.includes('<ultNSU>000000000000003</ultNSU>')) {
        return { status: 200, body: distribution('138', 6, 6, [[4, 'resNFe_v1.01', summaryOf(noteJ, 1, yesterday)], [5, 'resNFe_v1.01', summaryOf(noteK, 1, yesterday)], [6, 'resNFe_v1.01', summaryOf(noteL, 1, yesterday)]]) };
      }
      if (body.includes(`<chNFe>${noteJ.key}</chNFe>`)) return { status: 200, body: distribution('138', 0, 0, [[30, 'procNFe_v4.00', noteJ.xml]]) };
      return { status: 200, body: distribution('137', 5, 5) };
    };
    received.length = 0;
    await app.get(DfeService).tick();
    const events = received.filter((r) => r.path === '/event');
    const keyOf = (body: string) => /<chNFe>([0-9]{44})<\/chNFe>/.exec(body)?.[1];
    expect(new Set(events.map((r) => keyOf(r.body)))).toEqual(new Set([noteJ.key, noteK.key, noteL.key]));
    expect(events.every((r) => r.clientCertificate && r.body.includes('<SignatureValue>') && r.body.includes('<tpAmb>2</tpAmb>'))).toBe(true);

    const list = (await call('get', '/admin/purchase-invoices').expect(200)).body as Json[];
    expect(list.find((row) => row.access_key === noteJ.key)).toMatchObject({ source: 'download', confirmation: 'confirmed', status: 'review' });
    const summaries = (await call('get', '/admin/purchase-summaries').expect(200)).body as Json[];
    expect(summaries.some((s) => s.access_key === noteJ.key)).toBe(false);
    expect(summaries.find((s) => s.access_key === noteK.key)).toMatchObject({
      awareness_at: null, awareness_auto: false, awareness_message: 'Rejeição: Evento apresentado fora do prazo', awareness_unreachable: false,
    });
    // A falha de comunicação aparece na nota, com o código técnico e sem contar como recusa.
    expect(summaries.find((s) => s.access_key === noteL.key)).toMatchObject({
      awareness_at: null, awareness_unreachable: true, awareness_message: 'A Sefaz respondeu com erro (HTTP 503).', awareness_blocker: null,
    });

    // Antes de uma hora, a recusada não é tentada de novo.
    received.length = 0;
    await app.get(DfeService).runAutoAwareness();
    expect(received).toEqual([]);
    await call('post', `/admin/branches/${CENTRO}/dfe-awareness`).send({ enabled: false }).expect(200);
    expect(await status()).toMatchObject({ auto_awareness: false });
  });

  it('confirmação da operação: depois da conferência, pelo botão e pela rotina da filial', async () => {
    const DIPIRONA = '019a0000-0000-7000-8000-000000000027';
    // A nota de teste tem data fixa; a autorização (fora da assinatura) fica de ontem, dentro do prazo de 180 dias.
    const recent = (xml: string) => xml.replace(/<dhRecbto>[^<]+<\/dhRecbto>/, `<dhRecbto>${new Date(Date.now() - 86_400_000).toISOString()}</dhRecbto>`);
    const newNote = async () => {
      const note = buildNfe({ destCnpj: CENTRO_CNPJ, emitterCnpj: testCnpj(), afterSign: recent, items: [{ code: `OP-${randomInt(1e9)}`, ean: testGtin() }] });
      const id = await importXml(note.xml);
      const [item] = (await invoice(id)).items as Json[];
      await call('post', `/admin/purchase-invoice-items/${item.id as string}/duplicate`).send({ sourceProductId: DIPIRONA }).expect(201);
      return { id, key: note.key };
    };
    const checkIn = async (id: string) => {
      const [item] = (await invoice(id)).items as Json[];
      const view = (await call('get', `/admin/purchase-invoices/${id}/checkin`).expect(200)).body as Json;
      const fraction = Number(((view.items as Json[])[0].fraction as number | null) ?? 1);
      await call('post', `/admin/purchase-invoices/${id}/checkin`)
        .send({ counts: [{ itemId: item.id, stockQuantity: Math.round(Number(item.quantity) * fraction * 1000) / 1000 }] }).expect(200);
    };
    const confirmation = (id: string) => call('get', `/admin/purchase-invoices/${id}/operation-confirmation`).expect(200).then((r) => r.body as Json);
    const path = (id: string) => `/admin/purchase-invoices/${id}/operation-confirmation`;

    // Pelo botão: só depois da conferência, por quem gerencia as notas.
    const manual = await newNote();
    expect(await confirmation(manual.id)).toMatchObject({ status: null, blocker: 'checkin', can_confirm: false, auto_enabled: false });
    expect(codeOf(await call('post', path(manual.id)).expect(409))).toBe('FA320');
    await checkIn(manual.id);
    expect(await confirmation(manual.id)).toMatchObject({ status: null, blocker: null, can_confirm: true });
    expect(codeOf(await call('post', path(manual.id), OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', path('x')).expect(422))).toBe('FA005');

    respond = (route) => (route === '/event' ? { status: 200, body: eventResponse('596', 'Rejeição: Evento apresentado fora do prazo') } : { status: 500, body: '' });
    expect(codeOf(await call('post', path(manual.id)).expect(422))).toBe('FA319');
    expect(await confirmation(manual.id)).toMatchObject({ status: 'refused', message: 'Rejeição: Evento apresentado fora do prazo', can_confirm: true });
    // A Sefaz não respondeu: o pedido fica na fila para a rotina.
    respond = () => ({ status: 500, body: 'erro' });
    expect(codeOf(await call('post', path(manual.id)).expect(503))).toBe('FA944');
    expect(await confirmation(manual.id)).toMatchObject({ status: 'queued', auto: false, message: null });

    received.length = 0;
    respond = (route) => (route === '/event' ? { status: 200, body: eventResponse('135', 'Evento registrado e vinculado a NF-e') } : { status: 500, body: '' });
    expect((await call('post', path(manual.id)).expect(200)).body).toEqual({ protocol: '891260000000001' });
    expect(received[0].body).toContain(`<infEvento Id="ID210200${manual.key}01"><cOrgao>91</cOrgao><tpAmb>2</tpAmb><CNPJ>${CENTRO_CNPJ}</CNPJ>`);
    expect(received[0].body).toContain('<descEvento>Confirmacao da Operacao</descEvento>');
    expect(received[0].body).toContain('<SignatureValue>');
    expect(received[0].clientCertificate).toBe(true);
    expect(await confirmation(manual.id)).toMatchObject({ status: 'confirmed', protocol: '891260000000001', can_confirm: false });
    expect(codeOf(await call('post', path(manual.id)).expect(409))).toBe('FA322');
    expect(((await invoice(manual.id)).audit as Json[]).some((entry) => entry.kind === 'operation_confirmed')).toBe(true);

    // Pela rotina: a filial liga a opção e a conferência concluída vai para a fila.
    expect(codeOf(await call('post', `/admin/branches/${CENTRO}/dfe-confirmation`, OPERATOR).send({ enabled: true }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', `/admin/branches/${CENTRO}/dfe-confirmation`).send({ enabled: 1 }).expect(422))).toBe('FA005');
    await call('post', `/admin/branches/${CENTRO}/dfe-confirmation`).send({ enabled: true }).expect(200);
    expect(await status()).toMatchObject({ auto_confirmation: true });
    const automatic = await newNote();
    await checkIn(automatic.id);
    expect(await confirmation(automatic.id)).toMatchObject({ status: 'queued', auto: true, auto_enabled: true });
    received.length = 0;
    await app.get(DfeService).runConfirmations();
    const events = received.filter((r) => r.path === '/event');
    expect(events).toHaveLength(1);
    expect(events[0].body).toContain(`<infEvento Id="ID210200${automatic.key}01">`);
    expect(await confirmation(automatic.id)).toMatchObject({ status: 'confirmed', auto: true, requested_by_name: null });
    // Nada mais na fila: a rodada seguinte não chama a Sefaz.
    received.length = 0;
    await app.get(DfeService).runConfirmations();
    expect(received).toEqual([]);
    await call('post', `/admin/branches/${CENTRO}/dfe-confirmation`).send({ enabled: false }).expect(200);
    expect(await status()).toMatchObject({ auto_confirmation: false });
  });

  it('DFE_REAL_INVOICES=on busca na Sefaz de produção, com o NSU do zero', async () => {
    process.env.DFE_REAL_INVOICES = 'on';
    try {
      await requeue();
      respond = () => ({ status: 200, body: distribution('137', 0, 0) });
      received.length = 0;
      await app.get(DfeService).syncBranches();
      const pages = received.filter((r) => r.path === '/dist');
      expect(pages).toHaveLength(1);
      expect(pages[0].body).toContain('<tpAmb>1</tpAmb>');
      expect(pages[0].body).toContain('<ultNSU>000000000000000</ultNSU>');
      expect(await status()).toMatchObject({ sefaz_environment: 1, last_status: '137' });
    } finally {
      delete process.env.DFE_REAL_INVOICES;
    }
  });

  it('Sefaz fora do ar fica registrada como erro, sem derrubar a rodada', async () => {
    await requeue();
    respond = () => ({ status: 500, body: 'fora do ar' });
    await app.get(DfeService).tick();
    expect(await status()).toMatchObject({ last_error: 'FA944', last_status: null, last_message: 'A Sefaz respondeu com erro (HTTP 500).' });
  });
});
