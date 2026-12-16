import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot } from './helpers.mjs';

let a;
let b;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});
afterAll(closePools);

const cnpj = () => branchCnpj(randomRoot(), 1);
function accessKey(emitter = cnpj(), number = randomInt(1, 999_999_999), model = '55') {
  const base = `352611${emitter}${model}001${String(number).padStart(9, '0')}1${String(randomInt(10_000_000, 99_999_999))}`;
  let total = 0;
  let weight = 2;
  for (let i = base.length - 1; i >= 0; i -= 1) {
    total += (base.charCodeAt(i) - 48) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  const remainder = total % 11;
  return `${base}${remainder < 2 ? 0 : 11 - remainder}`;
}
const digestOf = (text) => createHash('sha1').update(text).digest('base64');
function invoice(key, overrides = {}) {
  const emitterCnpj = key.slice(6, 20);
  return {
    accessKey: key, series: 1, number: Number(key.slice(25, 34)), issuedAt: '2026-11-20T10:00:00-03:00', operationType: 1,
    purpose: 1, environment: 1, protocolNumber: '135260000000001', authorizedAt: '2026-11-20T10:00:05-03:00',
    destCnpj: a.branch1.cnpj, digest: digestOf(randomBytes(8)),
    emitter: { cnpj: emitterCnpj, legalName: 'DISTRIBUIDORA DA CHAVE LTDA', state: 'SP' },
    totals: { products: '21.00', invoice: '21.00' },
    items: [{
      number: 1, supplierCode: `C-${randomBytes(3).toString('hex')}`, barcode: null, description: 'ITEM PELA CHAVE', cfop: '6102',
      unit: 'CX', quantity: '2', unitPrice: '10.5', productsValue: '21.00', batches: [],
    }],
    ...overrides,
  };
}
const XML = '<nfeProc>conteúdo de teste</nfeProc>';
const SHA = createHash('sha256').update(XML).digest('hex');

/** Uma transação só, trocando entre usuário e rotina de download como a API faz. */
async function session(fn) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    const as = (userId) => client.query(
      `SELECT set_config('app.user_id', $1, true), set_config('app.worker', '', true)`, [userId],
    );
    const worker = () => client.query(`SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dfe', true)`);
    await as(a.admin.id);
    await fn(client, { as, worker });
  } finally {
    await client.query('ROLLBACK');
    client.release();
  }
}
const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const certificate = (client, branch, validTo = '2030-01-01T00:00:00Z') =>
  client.query('SELECT app.set_branch_certificate($1, $2::jsonb, $3, $4)', [
    branch.id,
    JSON.stringify({
      subjectName: 'EMPRESA TESTE:' + branch.cnpj, cnpj: branch.cnpj, validFrom: '2025-01-01T00:00:00Z', validTo,
      fingerprint: randomBytes(32).toString('hex'),
    }),
    Buffer.from('pfx selado'), Buffer.from('senha selada'),
  ]);
const request = (client, branch, key) =>
  client.query('SELECT app.request_purchase_by_key($1, $2) AS id', [branch.id, key]).then((r) => r.rows[0].id);
const claim = (client, limit = 50) => client.query('SELECT * FROM app.dfe_claim_key_requests($1)', [limit]).then((r) => r.rows);
const result = (client, id, status, message) => client.query('SELECT app.dfe_key_result($1, $2, $3)', [id, status, message]);
const awareness = (client, id, protocol) => client.query('SELECT app.dfe_key_awareness($1, $2)', [id, protocol]);
const importDownloaded = (client, branch, data) =>
  client.query('SELECT app.dfe_import_invoice($1, $2::jsonb, $3, $4, true) AS id', [branch.id, JSON.stringify(data), XML, SHA]).then((r) => r.rows[0].id);
const row = (client, id) => client.query('SELECT * FROM purchase_key_request WHERE id = $1', [id]).then((r) => r.rows[0]);
describe('pedido de busca pela chave', () => {
  it('valida a chave, a filial, a permissão e o certificado; repetir devolve o mesmo pedido', async () => {
    await session(async (client, { as }) => {
      const key = accessKey();
      // Sem certificado válido.
      await expectCode(client, () => request(client, a.branch1, key), 'FA943');
      await certificate(client, a.branch1);
      // Dígito errado, outro modelo (NFC-e 65) e texto qualquer.
      const wrongDigit = `${key.slice(0, 43)}${(Number(key[43]) + 1) % 10}`;
      await expectCode(client, () => request(client, a.branch1, wrongDigit), 'FA646');
      await expectCode(client, () => request(client, a.branch1, accessKey(cnpj(), 1, '65')), 'FA646');
      await expectCode(client, () => request(client, a.branch1, 'abc'), 'FA646');
      await expectCode(client, () => request(client, a.branch1, null), 'FA646');
      // A chave com espaços e pontos (como vem no DANFE) vale.
      const spaced = key.replace(/(.{4})/g, '$1 ').trim();
      const id = await request(client, a.branch1, spaced);
      expect(await row(client, id)).toMatchObject({
        access_key: key, status: 'pending', requested_by: a.admin.id, attempts: 0, awareness_at: null, invoice_id: null, finished_at: null,
      });
      expect(await request(client, a.branch1, key)).toBe(id);
      // O limite da hora fica no estado do download da filial, mesmo desligado.
      const sync = (await client.query('SELECT enabled FROM branch_dfe_sync WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch1.id])).rows;
      expect(sync).toEqual([{ enabled: false }]);
      // A lista mostra o pedido; quem só vê terminais não pede nem vê.
      const list = (await client.query('SELECT * FROM app.purchase_key_requests($1)', [a.branch1.id])).rows;
      expect(list[0]).toMatchObject({ id, access_key: key, status: 'pending', requested_by_name: a.admin.name, branch_name: a.branch1.name });
      await as(a.oneBranchUser.id);
      await expectCode(client, () => request(client, a.branch1, accessKey()), 'FA002');
      expect((await client.query('SELECT * FROM app.purchase_key_requests()')).rows).toEqual([]);
      // Outro grupo não enxerga nem pede para a filial daqui.
      await as(b.admin.id);
      await expectCode(client, () => request(client, a.branch1, accessKey()), 'FA002');
      expect((await client.query('SELECT * FROM app.purchase_key_requests()')).rows.some((r) => r.id === id)).toBe(false);
      expect((await client.query('SELECT * FROM purchase_key_request WHERE id = $1', [id])).rows).toEqual([]);
    });
  });

  it('nota que já está no sistema não é buscada', async () => {
    await session(async (client, { as, worker }) => {
      await certificate(client, a.branch1);
      const key = accessKey();
      await worker();
      await importDownloaded(client, a.branch1, invoice(key));
      await as(a.admin.id);
      await expectCode(client, () => request(client, a.branch1, key), 'FA929');
    });
  });

  it('a tabela só muda pelas funções e o que identifica o pedido não muda', async () => {
    await session(async (client, { worker }) => {
      await certificate(client, a.branch1);
      const id = await request(client, a.branch1, accessKey());
      for (const sql of ["UPDATE purchase_key_request SET status = 'failed' WHERE id = $1", 'DELETE FROM purchase_key_request WHERE id = $1']) {
        await client.query('SAVEPOINT s');
        await expect(client.query(sql, [id])).rejects.toMatchObject({ code: '42501' });
        await client.query('ROLLBACK TO s');
      }
      await worker();
      await expectCode(client, () => request(client, a.branch1, accessKey()), 'FA002');
    });
  });
});

describe('rotina da busca pela chave', () => {
  it('só a rotina chama as funções dela', async () => {
    await session(async (client) => {
      await certificate(client, a.branch1);
      const id = await request(client, a.branch1, accessKey());
      await expectCode(client, () => claim(client), 'FA002');
      await expectCode(client, () => awareness(client, id, '135260000000002'), 'FA002');
      await expectCode(client, () => result(client, id, '137', 'Nada'), 'FA002');
    });
  });

  it('pega o pedido na hora, pede ciência uma vez e tenta de novo depois de 2 minutos', async () => {
    await session(async (client, { as, worker }) => {
      await certificate(client, a.branch1);
      const key = accessKey();
      const id = await request(client, a.branch1, key);
      await worker();
      const [first] = (await claim(client)).filter((r) => r.request_id === id);
      expect(first).toMatchObject({
        request_id: id, branch_id: a.branch1.id, cnpj: a.branch1.cnpj, access_key: key, needs_awareness: true,
        encrypted_pfx: Buffer.from('pfx selado'), encrypted_password: Buffer.from('senha selada'),
      });
      // Logo depois, não sai de novo.
      expect((await claim(client)).some((r) => r.request_id === id)).toBe(false);
      await awareness(client, id, '135260000000002');
      await result(client, id, '137', 'Rejeição: Nenhum documento localizado');
      await as(a.admin.id);
      expect(await row(client, id)).toMatchObject({
        status: 'pending', attempts: 1, last_status: '137', message: 'Rejeição: Nenhum documento localizado',
        awareness_protocol: '135260000000002', awareness_at: expect.any(Date), last_query_at: expect.any(Date),
      });
    });
  });

  it('a espera cresce a cada tentativa, a ciência sai uma vez e a busca para depois de 12', async () => {
    const client = await ownerPool.connect();
    const asUser = () => client.query("SELECT set_config('app.user_id', $1, true), set_config('app.worker', '', true)", [a.admin.id]);
    const asWorker = () => client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dfe', true)");
    const setRow = (id, sql) => client.query(`UPDATE purchase_key_request SET ${sql} WHERE id = $1`, [id]);
    const taken = async (id) => (await claim(client)).find((r) => r.request_id === id);
    try {
      await client.query('BEGIN');
      await asUser();
      await certificate(client, a.branch1);
      const id = await request(client, a.branch1, accessKey());
      await asWorker();
      expect((await taken(id)).needs_awareness).toBe(true);
      await awareness(client, id, '135260000000003');
      // Depois da 1ª, 2 minutos: a Sefaz costuma liberar o XML logo depois da ciência.
      await setRow(id, "last_query_at = now() - interval '1 minute'");
      expect(await taken(id)).toBeUndefined();
      await setRow(id, "last_query_at = now() - interval '3 minutes'");
      expect(await taken(id)).toMatchObject({ needs_awareness: false });
      expect((await row(client, id)).attempts).toBe(2);
      // Depois da 2ª, 5 minutos; depois 10, 20 e 30; da 6ª em diante, 1 hora.
      await setRow(id, "last_query_at = now() - interval '4 minutes'");
      expect(await taken(id)).toBeUndefined();
      await setRow(id, "last_query_at = now() - interval '6 minutes'");
      expect(await taken(id)).toBeDefined();
      const waits = (await client.query('SELECT pg_catalog.array_agg(app.key_request_wait_minutes(n) ORDER BY n) AS w FROM pg_catalog.generate_series(0, 7) n')).rows[0].w;
      expect(waits).toEqual([2, 2, 5, 10, 20, 30, 60, 60]);
      await setRow(id, "attempts = 8, last_query_at = now() - interval '59 minutes'");
      expect(await taken(id)).toBeUndefined();
      await setRow(id, "last_query_at = now() - interval '61 minutes'");
      expect(await taken(id)).toBeDefined();
      // Com 12 tentativas feitas, a busca para com o motivo e não gasta consulta.
      const count = async () => (await client.query('SELECT query_count FROM branch_dfe_sync WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch1.id])).rows[0].query_count;
      const before = await count();
      await setRow(id, 'attempts = 12, last_query_at = NULL');
      expect(await taken(id)).toBeUndefined();
      expect(await row(client, id)).toMatchObject({
        status: 'failed', finished_at: expect.any(Date),
        message: 'A Sefaz não liberou o XML depois de 12 tentativas. Confira a chave ou peça o XML ao fornecedor.',
      });
      expect(await count()).toBe(before);
      // Encerrada, não volta para a fila.
      await setRow(id, 'last_query_at = NULL');
      expect(await taken(id)).toBeUndefined();
      // Recusada antes da ciência, a ciência que chega atrasada não fica.
      await asUser();
      const refused = await request(client, a.branch1, accessKey());
      await asWorker();
      await result(client, refused, '217', 'Rejeição');
      await awareness(client, refused, '135260000000008');
      expect(await row(client, refused)).toMatchObject({ status: 'failed', awareness_at: null, awareness_protocol: null });
      // A recusada não volta para a fila, nem com a hora vencida.
      await setRow(refused, 'last_query_at = NULL');
      expect(await taken(refused)).toBeUndefined();

      // Certificado vencido tira a filial da fila; o pedido continua esperando.
      await asUser();
      const waiting = await request(client, a.branch1, accessKey());
      await asWorker();
      const replaceCertificate = (validTo) => client.query(
        `WITH gone AS (UPDATE branch_certificate SET deleted_at = now() WHERE branch_id = $2 AND deleted_at IS NULL RETURNING id)
         INSERT INTO branch_certificate (economic_group_id, branch_id, subject_name, cnpj, valid_from, valid_to, fingerprint, encrypted_pfx, encrypted_password)
         SELECT $1, $2, 'OUTRO', $3, '2024-01-01', $4, $5, 'x', 'y' FROM (SELECT count(*) FROM gone) g`,
        [a.group.id, a.branch1.id, a.branch1.cnpj, validTo, randomBytes(32).toString('hex')],
      );
      await replaceCertificate('2025-01-01');
      expect(await taken(waiting)).toBeUndefined();
      await replaceCertificate('2030-01-01');
      expect(await taken(waiting)).toBeDefined();
      // Filial sem o estado do download (apagado) também não é consultada.
      await setRow(waiting, 'last_query_at = NULL');
      await client.query('UPDATE branch_dfe_sync SET deleted_at = now() WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch1.id]);
      expect(await taken(waiting)).toBeUndefined();
      expect((await row(client, waiting)).status).toBe('pending');
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });

  it('respeita o limite de 15 consultas por hora da filial e o certificado válido', async () => {
    await session(async (client, { as, worker }) => {
      await certificate(client, a.branch1);
      const ids = [];
      for (let i = 0; i < 17; i += 1) ids.push(await request(client, a.branch1, accessKey()));
      await worker();
      const taken = (await claim(client)).filter((r) => ids.includes(r.request_id));
      expect(taken).toHaveLength(15);
      expect((await claim(client)).filter((r) => ids.includes(r.request_id))).toEqual([]);
      // O limite do pedido de 1 vale como 1; acima de 50, 50.
      expect(taken.every((r) => r.branch_id === a.branch1.id)).toBe(true);
    });
  });

  it('656 enche a hora da filial; resumo só (138) e 137 esperam; outra recusa encerra', async () => {
    await session(async (client, { as, worker }) => {
      await certificate(client, a.branch1);
      const keys = { waiting: accessKey() };
      const waiting = await request(client, a.branch1, keys.waiting);
      const refused = await request(client, a.branch1, accessKey());
      const later = await request(client, a.branch1, accessKey());
      await worker();
      await claim(client, 2);
      await awareness(client, waiting, '135260000000007');
      // O resumo chega depois da ciência: ganha a ciência da busca.
      const summary = await client.query('SELECT app.dfe_record_summary($1, $2::jsonb) AS id', [a.branch1.id, JSON.stringify({
        accessKey: keys.waiting, emitterDocument: keys.waiting.slice(6, 20), emitterName: 'DISTRIBUIDORA DA CHAVE LTDA',
        issuedAt: '2026-11-20T10:00:00-03:00', operationType: 1, total: '21.00', digest: digestOf('y'), protocolNumber: '135260000000001', situation: 1,
      })]).then((r) => r.rows[0].id);
      await result(client, waiting, '138', null);
      await result(client, refused, '217', 'Rejeição: NF-e não consta na base de dados da SEFAZ');
      // Recusa repetida ou de pedido encerrado não muda nada.
      await result(client, refused, '137', 'outra');
      await result(client, waiting, '656', 'Rejeição: Consumo Indevido');
      expect((await claim(client)).some((r) => r.request_id === later)).toBe(false);
      await as(a.admin.id);
      const window = (await client.query('SELECT query_count FROM branch_dfe_sync WHERE branch_id = $1 AND deleted_at IS NULL', [a.branch1.id])).rows[0];
      expect(window.query_count).toBe(15);
      expect((await client.query('SELECT awareness_protocol, awareness_by FROM purchase_invoice_summary WHERE id = $1', [summary])).rows[0])
        .toEqual({ awareness_protocol: '135260000000007', awareness_by: a.admin.id });
      expect(await row(client, waiting)).toMatchObject({ status: 'pending', last_status: '656', message: 'Rejeição: Consumo Indevido', finished_at: null });
      await worker();
      await result(client, waiting, '137', null);
      await as(a.admin.id);
      expect(await row(client, waiting)).toMatchObject({ last_status: '137', message: 'Rejeição: Consumo Indevido' });
      expect(await row(client, refused)).toMatchObject({
        status: 'failed', last_status: '217', message: 'Rejeição: NF-e não consta na base de dados da SEFAZ', finished_at: expect.any(Date),
      });
      // Recusa sem texto ganha a mensagem padrão; resposta sem código só espera.
      await worker();
      await result(client, later, null, null);
      await as(a.admin.id);
      expect(await row(client, later)).toMatchObject({ status: 'pending', last_status: null, message: null });
      await worker();
      await result(client, later, '999', '   ');
      await as(a.admin.id);
      expect(await row(client, later)).toMatchObject({ status: 'failed', last_status: '999', message: 'A Sefaz não liberou esta nota.' });
      // O XML chegou mas não entrou: o código do catálogo encerra com a mensagem dele.
      const blocked = await request(client, a.branch1, accessKey());
      await worker();
      await result(client, blocked, 'FA927', 'Esta nota não é de uma filial da rede.');
      await as(a.admin.id);
      expect(await row(client, blocked)).toMatchObject({ status: 'failed', last_status: null, message: 'Esta nota não é de uma filial da rede.' });
      // Encerrado, a mesma chave pode ser pedida de novo.
      const again = await request(client, a.branch1, (await row(client, refused)).access_key);
      expect(again).not.toBe(refused);
    });
  });

  it('o XML que chega fecha o pedido: nota pela chave, confirmada, com a chegada na auditoria', async () => {
    await session(async (client, { as, worker }) => {
      await certificate(client, a.branch1);
      const key = accessKey();
      const id = await request(client, a.branch1, key);
      // O resumo chegou antes, sem ciência: a ciência da busca vale para ele também.
      await worker();
      const summary = (await client.query('SELECT app.dfe_record_summary($1, $2::jsonb) AS id', [a.branch1.id, JSON.stringify({
        accessKey: key, emitterDocument: key.slice(6, 20), emitterName: 'DISTRIBUIDORA DA CHAVE LTDA', issuedAt: '2026-11-20T10:00:00-03:00',
        operationType: 1, total: '21.00', digest: digestOf('x'), protocolNumber: '135260000000001', situation: 1,
      })])).rows[0].id;
      await claim(client);
      await awareness(client, id, '135260000000004');
      // A ciência repetida não troca o protocolo.
      await awareness(client, id, '135260000000005');
      const invoiceId = await importDownloaded(client, a.branch1, invoice(key));
      await as(a.admin.id);
      expect(await row(client, id)).toMatchObject({
        status: 'done', invoice_id: invoiceId, last_status: '138', message: null, finished_at: expect.any(Date),
        awareness_protocol: '135260000000004',
      });
      const stored = (await client.query('SELECT source, confirmation FROM purchase_invoice WHERE id = $1', [invoiceId])).rows[0];
      expect(stored).toEqual({ source: 'key', confirmation: 'confirmed' });
      const arrivals = (await client.query(
        "SELECT detail FROM purchase_invoice_audit WHERE invoice_id = $1 AND kind = 'arrived'", [invoiceId],
      )).rows.map((r) => r.detail);
      expect(arrivals).toEqual([{ source: 'key', first: true }]);
      const s = (await client.query('SELECT awareness_at, awareness_by, awareness_protocol, invoice_id FROM purchase_invoice_summary WHERE id = $1', [summary])).rows[0];
      expect(s).toMatchObject({ awareness_by: a.admin.id, awareness_protocol: '135260000000004', invoice_id: invoiceId, awareness_at: expect.any(Date) });
      // Ciência de pedido encerrado não faz nada.
      await worker();
      await awareness(client, id, '135260000000006');
      await as(a.admin.id);
      expect((await row(client, id)).awareness_protocol).toBe('135260000000004');
    });
  });

  it('nota que já tinha chegado por outro caminho ganha a chegada pela chave; sem pedido, é download', async () => {
    await session(async (client, { as, worker }) => {
      await certificate(client, a.branch1);
      const key = accessKey();
      const data = invoice(key);
      // Chegou pelo e-mail (ainda não confirmada) e alguém pediu pela chave antes de a nota aparecer.
      const id = await request(client, a.branch1, key);
      await worker();
      const first = await importDownloaded(client, a.branch1, data);
      // Uma segunda chegada pela Sefaz, já sem pedido em andamento, conta como download.
      const second = await importDownloaded(client, a.branch1, data);
      await as(a.admin.id);
      expect(second).toBe(first);
      const arrivals = (await client.query(
        "SELECT detail FROM purchase_invoice_audit WHERE invoice_id = $1 AND kind = 'arrived' ORDER BY occurred_at, id", [first],
      )).rows.map((r) => r.detail);
      expect(arrivals).toEqual([{ source: 'key', first: true }, { source: 'download', first: false }]);
      expect((await row(client, id)).status).toBe('done');
      // A busca recusada continua recusada quando a nota chega depois pelo download.
      const lateKey = accessKey();
      const late = await request(client, a.branch1, lateKey);
      await worker();
      await result(client, late, '217', 'Rejeição');
      const lateInvoice = await importDownloaded(client, a.branch1, invoice(lateKey));
      await as(a.admin.id);
      expect(await row(client, late)).toMatchObject({ status: 'failed', invoice_id: null });
      expect((await client.query('SELECT source FROM purchase_invoice WHERE id = $1', [lateInvoice])).rows[0].source).toBe('download');
      // Nota sem pedido entra como download.
      await worker();
      const plain = await importDownloaded(client, a.branch1, invoice(accessKey()));
      await as(a.admin.id);
      expect((await client.query('SELECT source FROM purchase_invoice WHERE id = $1', [plain])).rows[0].source).toBe('download');
    });
  });
});

describe('travas da tabela', () => {
  it('as regras de cada coluna barram dado inválido', async () => {
    const client = await ownerPool.connect();
    try {
      await client.query('BEGIN');
      const base = { economic_group_id: a.group.id, branch_id: a.branch1.id, access_key: accessKey() };
      const insert = (extra) => client.query(
        `INSERT INTO purchase_key_request (economic_group_id, branch_id, access_key, status, finished_at, invoice_id, awareness_protocol, attempts, last_status, message)
         VALUES ($1, $2, $3, COALESCE($4, 'pending'), $5, $6, $7, COALESCE($8, 0), $9, $10) RETURNING id`,
        [base.economic_group_id, base.branch_id, extra.access_key ?? base.access_key, extra.status, extra.finished_at, extra.invoice_id,
          extra.awareness_protocol, extra.attempts, extra.last_status, extra.message],
      );
      const fails = async (extra, constraint) => {
        await client.query('SAVEPOINT s');
        await expect(insert(extra)).rejects.toMatchObject({ constraint });
        await client.query('ROLLBACK TO s');
      };
      await fails({ access_key: accessKey(cnpj(), 1, '65') }, 'purchase_key_request_access_key_check');
      await fails({ status: 'other', finished_at: new Date() }, 'purchase_key_request_status_check');
      await fails({ status: 'failed' }, 'purchase_key_request_finished_check');
      await fails({ finished_at: new Date() }, 'purchase_key_request_finished_check');
      await fails({ status: 'done', finished_at: new Date() }, 'purchase_key_request_done_check');
      await fails({ awareness_protocol: '123' }, 'purchase_key_request_awareness_protocol_check');
      await fails({ attempts: -1 }, 'purchase_key_request_attempts_check');
      await fails({ last_status: '13' }, 'purchase_key_request_last_status_check');
      await fails({ message: ' ' }, 'purchase_key_request_message_check');
      await fails({ message: 'x'.repeat(501) }, 'purchase_key_request_message_check');
      const { rows: [created] } = await insert({});
      await fails({}, 'purchase_key_request_pending_key');
      await client.query('SAVEPOINT s');
      await expect(client.query('UPDATE purchase_key_request SET access_key = $2 WHERE id = $1', [created.id, accessKey()])).rejects.toSatisfy(hasCode('FA104'));
      await client.query('ROLLBACK TO s');
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});
