import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, randomRoot, submitFullCount } from './helpers.mjs';

// Confirmação da Operação (evento 210200) depois da conferência: fila da rotina, pedido na tela,
// interruptor da filial e o que impede a confirmação.

let a;

beforeAll(async () => {
  ({ a } = await createFixtures());
});
afterAll(closePools);

const cnpj = () => branchCnpj(randomRoot(), 1);
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
function accessKey(emitter, number) {
  const base = `352611${emitter}55001${String(number).padStart(9, '0')}1${String(randomInt(10_000_000, 99_999_999))}`;
  let total = 0;
  let weight = 2;
  for (let i = base.length - 1; i >= 0; i -= 1) {
    total += (base.charCodeAt(i) - 48) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  const remainder = total % 11;
  return `${base}${remainder < 2 ? 0 : 11 - remainder}`;
}
const daysAgo = (days) => new Date(Date.now() - days * 86_400_000).toISOString();
const XML = '<nfeProc>conteúdo de teste</nfeProc>';

/** Uma transação só, trocando entre usuário e rotina de download como a API faz. */
async function session(fn) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    const as = (userId) => client.query(`SELECT set_config('app.user_id', $1, true), set_config('app.worker', '', true)`, [userId]);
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
const certificate = (client, branch) =>
  client.query('SELECT app.set_branch_certificate($1, $2::jsonb, $3, $4)', [
    branch.id,
    JSON.stringify({
      subjectName: 'EMPRESA TESTE:' + branch.cnpj, cnpj: branch.cnpj, validFrom: '2025-01-01T00:00:00Z', validTo: '2030-01-01T00:00:00Z',
      fingerprint: randomBytes(32).toString('hex'),
    }),
    Buffer.from('pfx selado'), Buffer.from('senha selada'),
  ]);
/** Nota de compra de um item, com o produto ligado pelo código de barras. */
async function invoice(client, { authorizedDaysAgo = 2, environment = 2 } = {}) {
  const barcode = gtin();
  await client.query('SELECT app.create_product($1::jsonb)', [JSON.stringify({ displayName: `Produto ${randomBytes(4).toString('hex')}`, barcode })]);
  const emitter = cnpj();
  const number = randomInt(1, 999_999_999);
  const data = {
    accessKey: accessKey(emitter, number), series: 1, number, issuedAt: daysAgo(authorizedDaysAgo), operationType: 1,
    purpose: 1, environment, protocolNumber: '135260000000001', authorizedAt: daysAgo(authorizedDaysAgo),
    destCnpj: a.branch1.cnpj, emitter: { cnpj: emitter, legalName: 'DISTRIBUIDORA DA CONFIRMACAO LTDA', state: 'SP' },
    totals: { products: '21.00', invoice: '21.00' },
    items: [{ number: 1, supplierCode: `C-${randomBytes(3).toString('hex')}`, barcode, description: 'ITEM DE TESTE', ncm: '30049099',
      cfop: '6102', unit: 'CX', quantity: '2.0000', unitPrice: '10.5', productsValue: '21.00', batches: [] }],
  };
  const { rows } = await client.query('SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id', [
    JSON.stringify(data), XML, createHash('sha256').update(XML).digest('hex'),
  ]);
  return { id: rows[0].id, accessKey: data.accessKey };
}
const auto = (client, enabled = true) => client.query('SELECT app.set_dfe_auto_confirmation($1, $2)', [a.branch1.id, enabled]);
const view = (client, id) => client.query('SELECT app.purchase_operation_confirmation($1) AS c', [id]).then((r) => r.rows[0].c);
const claim = (client, environment = 2) =>
  client.query('SELECT * FROM app.dfe_claim_confirmations($1::smallint, 50)', [environment]).then((r) => r.rows.filter((row) => row.branch_id === a.branch1.id));
const result = (client, id, registered, protocol, message) =>
  client.query('SELECT app.dfe_confirmation_result($1, $2, $3, $4)', [id, registered, protocol, message]);
const target = (client, id, environment = 2) =>
  client.query('SELECT * FROM app.operation_confirmation_target($1, $2::smallint)', [id, environment]).then((r) => r.rows[0]);
const record = (client, id, registered, protocol, message) =>
  client.query('SELECT app.record_operation_confirmation($1, $2, $3, $4)', [id, registered, protocol, message]);
const audit = (client, id) =>
  client.query("SELECT kind, detail, user_id FROM purchase_invoice_audit WHERE invoice_id = $1 AND kind = 'operation_confirmed'", [id]).then((r) => r.rows);

describe('confirmação da operação', () => {
  it('só quem cuida do fiscal liga a opção, e só a rotina chama as funções dela', async () => {
    await session(async (client, { as }) => {
      await as(a.oneBranchUser.id);
      await expectCode(client, () => auto(client), 'FA002');
      await as(a.admin.id);
      await expectCode(client, () => claim(client), 'FA002');
      await expectCode(client, () => result(client, a.branch1.id, true, null, null), 'FA002');
      const status = async () => (await client.query('SELECT * FROM app.dfe_sync_status()')).rows.find((row) => row.branch_id === a.branch1.id);
      expect(await status()).toMatchObject({ auto_confirmation: false });
      await auto(client);
      // Ligar a confirmação não liga o download nem a ciência.
      expect(await status()).toMatchObject({ auto_confirmation: true, enabled: false, auto_awareness: false });
      await auto(client, false);
      expect(await status()).toMatchObject({ auto_confirmation: false });
    });
  });

  it('desligada por padrão: a conferência não põe nada na fila, e o botão confirma', async () => {
    await session(async (client, { worker, as }) => {
      await certificate(client, a.branch1);
      const note = await invoice(client);
      // Antes da conferência: a etapa explica o que falta e o pedido é recusado.
      expect(await view(client, note.id)).toMatchObject({ status: null, blocker: 'checkin', can_confirm: false, auto_enabled: false, has_certificate: true });
      await expectCode(client, () => target(client, note.id), 'FA320');
      await submitFullCount(client, note.id);
      expect(await view(client, note.id)).toMatchObject({ status: null, blocker: null, can_confirm: true });
      await worker();
      expect(await claim(client)).toEqual([]);

      await as(a.admin.id);
      // Nota de outro ambiente da Sefaz não é enviada.
      await expectCode(client, () => target(client, note.id, 1), 'FA321');
      const sent = await target(client, note.id);
      expect(sent).toMatchObject({ access_key: note.accessKey, cnpj: a.branch1.cnpj });
      expect(Buffer.isBuffer(sent.encrypted_pfx)).toBe(true);
      expect(await view(client, note.id)).toMatchObject({ status: 'queued', auto: false, requested_by_name: a.admin.name, attempts: 0 });
      // Acabou de ser enviada pela tela: a rotina não reenvia na mesma hora.
      await worker();
      expect(await claim(client)).toEqual([]);
      await as(a.admin.id);
      await record(client, note.id, true, '135260000000777', null);
      expect(await view(client, note.id)).toMatchObject({ status: 'confirmed', protocol: '135260000000777', blocker: null, can_confirm: false, message: null });
      expect((await view(client, note.id)).confirmed_at).not.toBeNull();
      expect(await audit(client, note.id)).toEqual([{ kind: 'operation_confirmed', detail: {}, user_id: a.admin.id }]);
      await expectCode(client, () => target(client, note.id), 'FA322');
      await expectCode(client, () => record(client, note.id, true, null, null), 'FA006');
    });
  });

  it('recusa da Sefaz na tela fica com o motivo e pode ser tentada de novo', async () => {
    await session(async (client) => {
      await certificate(client, a.branch1);
      const note = await invoice(client);
      await submitFullCount(client, note.id);
      await target(client, note.id);
      await record(client, note.id, false, null, `  ${'x'.repeat(600)}  `);
      const refused = await view(client, note.id);
      expect(refused).toMatchObject({ status: 'refused', attempts: 1, can_confirm: true, confirmed_at: null });
      expect(refused.message).toHaveLength(500);
      expect(await audit(client, note.id)).toEqual([]);
      await target(client, note.id);
      expect(await view(client, note.id)).toMatchObject({ status: 'queued', attempts: 0, message: null });
      await record(client, note.id, true, 'protocolo fora do padrão', null);
      expect(await view(client, note.id)).toMatchObject({ status: 'confirmed', protocol: null });
    });
  });

  it('sem permissão de gerenciar as notas, sem certificado ou sem a nota: não envia', async () => {
    await session(async (client, { as }) => {
      const note = await invoice(client);
      await submitFullCount(client, note.id);
      await expectCode(client, () => target(client, note.id), 'FA943');
      await certificate(client, a.branch1);
      await expectCode(client, () => target(client, a.branch1.id), 'FA006');
      await as(a.oneBranchUser.id);
      await expectCode(client, () => target(client, note.id), 'FA002');
      await expectCode(client, () => record(client, note.id, true, null, null), 'FA002');
    });
  });

  it('ligada: concluir a conferência põe na fila, a rotina envia e três recusas encerram', async () => {
    await session(async (client, { as, worker }) => {
      await certificate(client, a.branch1);
      const earlier = await invoice(client);
      await submitFullCount(client, earlier.id);
      await auto(client);
      // Ligar não confirma o que já estava conferido.
      expect(await view(client, earlier.id)).toMatchObject({ status: null, auto_enabled: true });
      const first = await invoice(client);
      const second = await invoice(client);
      await submitFullCount(client, first.id);
      await submitFullCount(client, second.id);
      expect(await view(client, first.id)).toMatchObject({ status: 'queued', auto: true, requested_by_name: null });

      await worker();
      // A fila só entrega notas do ambiente da Sefaz em uso.
      expect(await claim(client, 1)).toEqual([]);
      const claimed = await claim(client);
      expect(claimed.map((row) => row.access_key).sort()).toEqual([first.accessKey, second.accessKey].sort());
      expect(claimed[0]).toMatchObject({ cnpj: a.branch1.cnpj });
      // Reservadas: não saem de novo na mesma hora (falha de rede tenta depois, sem contar tentativa).
      expect(await claim(client)).toEqual([]);
      const idOf = (note) => claimed.find((row) => row.access_key === note.accessKey).confirmation_id;
      await result(client, idOf(first), true, '135260000000888', null);
      await result(client, idOf(second), false, null, 'Rejeição: evento fora do prazo');
      await as(a.admin.id);
      expect(await view(client, first.id)).toMatchObject({ status: 'confirmed', auto: true, protocol: '135260000000888' });
      expect(await audit(client, first.id)).toEqual([{ kind: 'operation_confirmed', detail: { auto: true }, user_id: null }]);
      expect(await view(client, second.id)).toMatchObject({ status: 'queued', attempts: 1, message: 'Rejeição: evento fora do prazo' });

      // A rotina tenta de novo a cada hora; na terceira recusa a nota fica para a tela.
      await worker();
      await result(client, idOf(second), false, null, 'Rejeição: evento fora do prazo');
      await result(client, idOf(second), false, null, 'Rejeição: evento fora do prazo');
      // Resposta repetida de uma nota já confirmada não muda nada.
      await result(client, idOf(first), false, null, 'atrasada');
      await as(a.admin.id);
      expect(await view(client, second.id)).toMatchObject({ status: 'refused', attempts: 3, can_confirm: true });
      expect(await view(client, first.id)).toMatchObject({ status: 'confirmed', message: null });
    });
  });

  it('nota cancelada, descartada ou com mais de 180 dias não é confirmada', async () => {
    await session(async (client, { worker, as }) => {
      await certificate(client, a.branch1);
      await auto(client);
      const old = await invoice(client, { authorizedDaysAgo: 181 });
      await submitFullCount(client, old.id);
      expect(await view(client, old.id)).toMatchObject({ status: null, blocker: 'deadline', can_confirm: false });
      await expectCode(client, () => target(client, old.id), 'FA321');

      const cancelled = await invoice(client);
      await submitFullCount(client, cancelled.id);
      expect(await view(client, cancelled.id)).toMatchObject({ status: 'queued', blocker: null });
      // O fornecedor cancelou depois de a nota entrar na fila: a rotina não envia.
      await worker();
      await client.query('SELECT app.dfe_record_cancellation($1, $2)', [a.branch1.id, cancelled.accessKey]);
      expect(await claim(client)).toEqual([]);
      await as(a.admin.id);
      expect(await view(client, cancelled.id)).toMatchObject({ blocker: 'cancelled', can_confirm: false });
      await expectCode(client, () => target(client, cancelled.id), 'FA321');
    });
  });
});
