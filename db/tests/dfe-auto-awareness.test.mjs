import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, branchCnpj, closePools, createFixtures, hasCode, ownerPool, randomRoot } from './helpers.mjs';

let a;

beforeAll(async () => {
  ({ a } = await createFixtures());
});
afterAll(closePools);

function accessKey() {
  const base = `352611${branchCnpj(randomRoot(), 1)}55001${String(randomInt(1, 999_999_999)).padStart(9, '0')}1${String(randomInt(10_000_000, 99_999_999))}`;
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
const summaryData = (overrides = {}) => ({
  accessKey: accessKey(), emitterDocument: branchCnpj(randomRoot(), 1), emitterName: 'DISTRIBUIDORA DA CIENCIA LTDA',
  issuedAt: daysAgo(1), operationType: 1, total: '21.00', digest: createHash('sha1').update(randomBytes(8)).digest('base64'),
  protocolNumber: '135260000000001', situation: 1, ...overrides,
});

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
const enable = (client, branch, enabled = true) => client.query('SELECT app.set_dfe_sync($1, $2)', [branch.id, enabled]);
const auto = (client, branch, enabled = true) => client.query('SELECT app.set_dfe_auto_awareness($1, $2)', [branch.id, enabled]);
const claimBranches = (client, environment) =>
  client.query('SELECT * FROM app.dfe_claim_branches(50, $1::smallint)', [environment]).then((r) => r.rows.filter((row) => row.branch_id === a.branch1.id));
const finish = (client, branch, result) => client.query('SELECT app.dfe_finish_branch($1, $2::jsonb)', [branch.id, JSON.stringify(result)]);
const record = (client, branch, data) =>
  client.query('SELECT app.dfe_record_summary($1, $2::jsonb) AS id', [branch.id, JSON.stringify(data)]).then((r) => r.rows[0].id);
const claimAwareness = (client, environment = 2) =>
  client.query('SELECT * FROM app.dfe_claim_awareness($1::smallint, 50)', [environment]).then((r) => r.rows.filter((row) => row.branch_id === a.branch1.id));
const result = (client, id, registered, protocol, message) =>
  client.query('SELECT app.dfe_awareness_result($1, $2, $3, $4)', [id, registered, protocol, message]);
/** Lê o resumo como o Administrador e volta à rotina. */
async function summaryRow(client, id, { as, worker }) {
  await as(a.admin.id);
  const { rows } = await client.query('SELECT * FROM app.list_purchase_summaries($1)', [a.branch1.id]);
  await worker();
  return rows.find((row) => row.id === id);
}
/** Filial ligada, com certificado e uma busca já feita no ambiente. */
async function ready(client, { as, worker }, environment = 2) {
  await certificate(client, a.branch1);
  await enable(client, a.branch1);
  await worker();
  expect(await claimBranches(client, environment)).toHaveLength(1);
  await finish(client, a.branch1, { status: '137', waitMinutes: 60 });
  await as(a.admin.id);
}

describe('ciência automática', () => {
  it('só quem cuida do fiscal liga, e só a rotina chama as funções dela', async () => {
    await session(async (client, { as, worker }) => {
      await as(a.oneBranchUser.id);
      await expectCode(client, () => auto(client, a.branch1), 'FA002');
      await as(a.admin.id);
      await expectCode(client, () => claimAwareness(client), 'FA002');
      await expectCode(client, () => result(client, a.branch1.id, true, null, null), 'FA002');
      await auto(client, a.branch1);
      const status = async () => (await client.query('SELECT * FROM app.dfe_sync_status()')).rows.find((row) => row.branch_id === a.branch1.id);
      // Ligar a ciência não liga o download.
      expect(await status()).toMatchObject({ enabled: false, auto_awareness: true, sefaz_environment: null });
      await auto(client, a.branch1, false);
      expect(await status()).toMatchObject({ auto_awareness: false });
      await worker();
      expect(await claimAwareness(client)).toEqual([]);
    });
  });

  it('tirada da lista: some dos contadores, a rotina não dá a ciência, e volta com o registro de quem tirou', async () => {
    await session(async (client, ctx) => {
      await ready(client, ctx);
      await auto(client, a.branch1);
      await ctx.worker();
      const id = await record(client, a.branch1, summaryData());
      await ctx.as(a.admin.id);
      const set = (ids, dismissed, reason = null) =>
        client.query('SELECT app.set_purchase_summaries_dismissed($1::uuid[], $2, $3) AS n', [ids, dismissed, reason]).then((r) => r.rows[0].n);
      const counts = async () => ({
        panel: (await client.query('SELECT app.purchase_entry_panel($1) AS p', [a.branch1.id])).rows[0].p.cards.awaiting_summaries,
        status: Number((await client.query('SELECT * FROM app.dfe_sync_status()')).rows.find((row) => row.branch_id === a.branch1.id).waiting_awareness),
      });
      const before = await counts();
      await expectCode(client, () => set([id], true, '  '), 'FA302');
      await expectCode(client, () => set([id, a.branch1.id], true, 'Engano'), 'FA006');
      await expectCode(client, () => set([], true, 'Engano'), 'FA006');
      expect(await set([id], true, 'Nota fora do prazo')).toBe(1);
      // De novo: não muda nada nem troca o motivo.
      expect(await set([id], true, 'Outro motivo')).toBe(0);
      expect(await counts()).toEqual({ panel: before.panel - 1, status: before.status - 1 });
      expect(await summaryRow(client, id, ctx)).toMatchObject({ dismissed: true, dismiss_reason: 'Nota fora do prazo', dismissed_by_name: a.admin.name });
      expect(await claimAwareness(client)).toEqual([]);

      await ctx.as(a.admin.id);
      expect(await set([id], false)).toBe(1);
      expect(await counts()).toEqual(before);
      expect(await summaryRow(client, id, ctx)).toMatchObject({ dismissed: false, dismiss_reason: 'Nota fora do prazo' });
      expect((await claimAwareness(client)).map((row) => row.summary_id)).toEqual([id]);
    });
  });

  it('desligada por padrão: o resumo espera a ciência na tela', async () => {
    await session(async (client, ctx) => {
      await ready(client, ctx);
      await ctx.worker();
      await record(client, a.branch1, summaryData());
      expect(await claimAwareness(client)).toEqual([]);
    });
  });

  it('ligada: a rotina pega o resumo novo, registra a ciência e o XML entra na fila', async () => {
    await session(async (client, ctx) => {
      await ready(client, ctx);
      await auto(client, a.branch1);
      await ctx.worker();
      const data = summaryData();
      const id = await record(client, a.branch1, data);
      // Fora do prazo de 10 dias, nota de saída e nota cancelada ficam de fora.
      await record(client, a.branch1, summaryData({ issuedAt: daysAgo(11) }));
      await record(client, a.branch1, summaryData({ operationType: 0 }));
      await record(client, a.branch1, summaryData({ situation: 3 }));
      const claimed = await claimAwareness(client);
      expect(claimed).toHaveLength(1);
      expect(claimed[0]).toMatchObject({ summary_id: id, access_key: data.accessKey, cnpj: a.branch1.cnpj });
      expect(claimed[0].encrypted_pfx.toString()).toBe('pfx selado');
      // Já reservado: a rodada seguinte não repete.
      expect(await claimAwareness(client)).toEqual([]);

      await result(client, id, true, '891260000000001', null);
      expect(await summaryRow(client, id, ctx)).toMatchObject({ awareness_auto: true, awareness_by_name: null, awareness_message: null });
      expect((await summaryRow(client, id, ctx)).awareness_at).not.toBeNull();
      const { rows } = await client.query('SELECT * FROM app.dfe_claim_queries(2::smallint, 50)');
      expect(rows.some((row) => row.access_key === data.accessKey && row.kind === 'xml')).toBe(true);
    });
  });

  it('recusa da Sefaz guarda o motivo, tenta de novo em uma hora e para na terceira', async () => {
    // Gravando de verdade (o grupo é só deste arquivo), para o dono do banco adiantar o relógio.
    const step = async (role, fn) => {
      const client = await appPool.connect();
      try {
        await client.query('BEGIN');
        await client.query(`SELECT set_config('app.user_id', $1, true), set_config('app.worker', $2, true)`,
          role === 'worker' ? ['', 'dfe'] : [a.admin.id, '']);
        const value = await fn(client);
        await client.query('COMMIT');
        return value;
      } catch (error) {
        await client.query('ROLLBACK');
        throw error;
      } finally {
        client.release();
      }
    };
    const branch = a.branch2;
    const mine = (rows) => rows.filter((row) => row.branch_id === branch.id);
    await step('admin', async (client) => {
      await certificate(client, branch);
      await enable(client, branch);
      await auto(client, branch);
    });
    const id = await step('worker', async (client) => {
      await client.query('SELECT * FROM app.dfe_claim_branches(50, 2::smallint)');
      await finish(client, branch, { status: '137', waitMinutes: 60 });
      return record(client, branch, summaryData());
    });
    const claim = () => step('worker', async (client) => mine((await client.query('SELECT * FROM app.dfe_claim_awareness(2::smallint, 50)')).rows));
    const hourLater = () => ownerPool.query(`UPDATE purchase_invoice_summary SET awareness_attempt_at = now() - interval '2 hours' WHERE id = $1`, [id]);
    const row = () => step('admin', async (client) =>
      (await client.query('SELECT * FROM app.list_purchase_summaries($1)', [branch.id])).rows.find((item) => item.id === id));

    for (let attempt = 1; attempt <= 3; attempt += 1) {
      expect(await claim()).toHaveLength(1);
      await step('worker', (client) => result(client, id, false, null, ' Rejeição: NF-e não consta na base de dados da SEFAZ '));
      // Antes de uma hora não repete.
      expect(await claim()).toEqual([]);
      await hourLater();
    }
    // Três recusas: fica para a ciência na tela, com o motivo.
    expect(await claim()).toEqual([]);
    expect(await row()).toMatchObject({ awareness_at: null, awareness_message: 'Rejeição: NF-e não consta na base de dados da SEFAZ' });
    // Falha de rede não conta tentativa: só a hora de espera.
    await step('admin', (client) => auto(client, branch));
    expect(await claim()).toHaveLength(1);
    await hourLater();
    expect(await claim()).toHaveLength(1);
    // A ciência na tela limpa o motivo.
    await step('worker', (client) => result(client, id, false, null, 'Rejeição'));
    await step('admin', (client) => client.query('SELECT app.record_awareness($1, $2)', [id, '891260000000002']));
    expect(await row()).toMatchObject({ awareness_auto: false, awareness_message: null });
    expect((await row()).awareness_at).not.toBeNull();
    await step('admin', (client) => enable(client, branch, false));
  });

  it('falha de comunicação fica no resumo sem contar recusa, e a lista diz por que a rotina parou', async () => {
    await session(async (client, { as, worker }) => {
      const failure = (id, message) => client.query('SELECT app.dfe_awareness_failure($1, $2)', [id, message]);
      const answer = (key, message) => client.query('SELECT app.dfe_summary_query_result($1, $2, $3)', [a.branch1.id, key, message]);
      await expectCode(client, () => failure(a.branch1.id, 'x'), 'FA002');
      await expectCode(client, () => answer(accessKey(), 'x'), 'FA002');
      await ready(client, { as, worker });
      await auto(client, a.branch1);
      await worker();
      const fresh = summaryData();
      const id = await record(client, a.branch1, fresh);
      const old = await record(client, a.branch1, summaryData({ issuedAt: daysAgo(11) }));
      expect(await summaryRow(client, id, { as, worker })).toMatchObject({
        awareness_unreachable: false, awareness_blocker: null, last_query_message: null,
      });
      // Nota de mais de 10 dias: a rotina não pega, e a lista diz o porquê.
      expect((await claimAwareness(client)).map((row) => row.summary_id)).toEqual([id]);
      expect(await summaryRow(client, old, { as, worker })).toMatchObject({ awareness_blocker: 'old' });

      // A Sefaz não respondeu: o motivo aparece, não conta como recusa e a rotina tenta na hora seguinte.
      await failure(id, ' A Sefaz não respondeu em 30 segundos. ');
      expect(await summaryRow(client, id, { as, worker })).toMatchObject({
        awareness_at: null, awareness_unreachable: true, awareness_message: 'A Sefaz não respondeu em 30 segundos.', awareness_blocker: null,
      });
      await failure(id, null);
      expect(await summaryRow(client, id, { as, worker })).toMatchObject({ awareness_message: 'A comunicação com a Sefaz falhou.' });
      expect(await claimAwareness(client)).toEqual([]);
      await as(a.admin.id);
      await auto(client, a.branch1);
      await worker();
      // Três recusas da Sefaz: aí sim a rotina para, e a lista avisa.
      for (let attempt = 1; attempt <= 3; attempt += 1) {
        await result(client, id, false, null, 'Rejeição: Evento apresentado fora do prazo');
      }
      expect(await summaryRow(client, id, { as, worker })).toMatchObject({
        awareness_unreachable: false, awareness_blocker: 'attempts', awareness_message: 'Rejeição: Evento apresentado fora do prazo',
      });
      // Com a ciência automática desligada, não há o que explicar.
      await as(a.admin.id);
      await auto(client, a.branch1, false);
      expect(await summaryRow(client, old, { as, worker })).toMatchObject({ awareness_blocker: null });

      // Depois da ciência, a consulta do XML guarda a última resposta da Sefaz.
      await result(client, id, true, '135260000000007', null);
      await answer(fresh.accessKey, ' A Sefaz já tem a nota, mas ainda não liberou o XML completo. ');
      expect(await summaryRow(client, id, { as, worker })).toMatchObject({
        awareness_auto: true, awareness_message: null, awareness_blocker: null,
        last_query_message: 'A Sefaz já tem a nota, mas ainda não liberou o XML completo.',
      });
      await answer(fresh.accessKey, null);
      expect(await summaryRow(client, id, { as, worker })).toMatchObject({ last_query_message: null });
    });
  });

  it('o NSU recomeça quando o ambiente da busca muda, e a ciência só sai no ambiente da última busca', async () => {
    await session(async (client, ctx) => {
      await certificate(client, a.branch1);
      await enable(client, a.branch1);
      await auto(client, a.branch1);
      await ctx.worker();
      expect(await claimBranches(client, 2)).toMatchObject([{ last_nsu: '000000000000000' }]);
      // Sem resposta da Sefaz (falha de conexão): ligar de novo põe a filial na fila na hora.
      await finish(client, a.branch1, { ultNsu: '000000000000050', error: 'FA944', waitMinutes: 15 });
      const id = await record(client, a.branch1, summaryData());
      expect(await claimAwareness(client, 1)).toEqual([]);

      const due = async () => {
        await ctx.as(a.admin.id);
        await enable(client, a.branch1, false);
        await enable(client, a.branch1);
        await ctx.worker();
      };
      // Mesmo ambiente: continua de onde parou.
      await due();
      expect(await claimBranches(client, 2)).toMatchObject([{ last_nsu: '000000000000050' }]);
      await finish(client, a.branch1, { error: 'FA944', waitMinutes: 15 });
      // Outro ambiente: do zero.
      await due();
      expect(await claimBranches(client, 1)).toMatchObject([{ last_nsu: '000000000000000' }]);
      await finish(client, a.branch1, { status: '137', waitMinutes: 60 });
      await ctx.as(a.admin.id);
      const { rows } = await client.query('SELECT * FROM app.dfe_sync_status()');
      expect(rows.find((row) => row.branch_id === a.branch1.id)).toMatchObject({ sefaz_environment: 1, auto_awareness: true, last_nsu: '000000000000000', max_nsu: null });
      // A Sefaz respondeu que não há documentos: ligar de novo não fura a espera de uma hora.
      await due();
      expect(await claimBranches(client, 1)).toEqual([]);
      await ctx.worker();
      expect(await claimAwareness(client, 2)).toEqual([]);
      expect((await claimAwareness(client, 1)).map((row) => row.summary_id)).toEqual([id]);
    });
  });

  it('a posição só anda para a frente, e a rejeição da Sefaz não mexe nela', async () => {
    await session(async (client, ctx) => {
      await certificate(client, a.branch1);
      await enable(client, a.branch1);
      await ctx.worker();
      await claimBranches(client, 1);
      await finish(client, a.branch1, { status: '138', ultNsu: '000000000000040', maxNsu: '000000000000090', waitMinutes: 1 });
      // 656 vem com os NSU zerados.
      await finish(client, a.branch1, { status: '656', message: 'Consumo Indevido', ultNsu: '000000000000000', maxNsu: '000000000000000', waitMinutes: 62 });
      await ctx.as(a.admin.id);
      const row = async () => (await client.query('SELECT * FROM app.dfe_sync_status()')).rows.find((item) => item.branch_id === a.branch1.id);
      expect(await row()).toMatchObject({ last_status: '656', last_nsu: '000000000000040', max_nsu: '000000000000090' });
      await ctx.worker();
      await finish(client, a.branch1, { status: '137', ultNsu: '000000000000010', maxNsu: '000000000000095', waitMinutes: 62 });
      await ctx.as(a.admin.id);
      expect(await row()).toMatchObject({ last_status: '137', last_nsu: '000000000000040', max_nsu: '000000000000095' });
    });
  });
});
