import { createHash, randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asOwner, branchCnpj, closePools, createFixtures, hasCode, randomRoot } from './helpers.mjs';

// E-mail da filial (parte 3c): leitura da caixa de entrada. Posição da leitura por conta, pausa
// por senha recusada (também para o envio), importação só da nota da própria filial e o registro
// de cada mensagem lida.

let a;
let b;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
});
afterAll(closePools);

const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const asMail = (client) => client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'mail', true)");
const asPerson = (client, user) => client.query("SELECT set_config('app.user_id', $1, true), set_config('app.worker', '', true)", [user.id]);
const cnpj = () => branchCnpj(randomRoot(), 1);
function accessKey(emitter = cnpj(), number = randomInt(1, 999_999_999)) {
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
function invoice(dest, overrides = {}) {
  const emitterCnpj = cnpj();
  const number = randomInt(1, 999_999_999);
  return {
    accessKey: accessKey(emitterCnpj, number), series: 1, number, issuedAt: '2026-11-20T10:00:00-03:00', operationType: 1,
    purpose: 1, environment: 1, protocolNumber: '135260000000001', authorizedAt: '2026-11-20T10:00:05-03:00',
    destCnpj: dest.cnpj, digest: createHash('sha1').update(randomBytes(8)).digest('base64'),
    emitter: { cnpj: emitterCnpj, legalName: 'DISTRIBUIDORA DO EMAIL LTDA', state: 'SP' },
    totals: { products: '21.00', invoice: '21.00' },
    items: [{
      number: 1, supplierCode: `C-${randomBytes(3).toString('hex')}`, barcode: null, description: 'ITEM DO EMAIL', cfop: '6102',
      unit: 'CX', quantity: '2', unitPrice: '10.5', productsValue: '21.00', batches: [],
    }],
    ...overrides,
  };
}
const XML = '<nfeProc>conteúdo de teste</nfeProc>';
const SHA = createHash('sha256').update(XML).digest('hex');

/** Conta de e-mail da filial com a leitura ligada (direto na tabela, como o dono do banco). */
async function mailAccount(client, branch, overrides = {}) {
  const { rows: [row] } = await client.query(
    `INSERT INTO branch_mail_account (economic_group_id, branch_id, address, smtp_host, smtp_port, imap_host, imap_port,
                                      encrypted_password, password_set_at, fetch_invoices, send_corrections)
     SELECT c.economic_group_id, b.id, 'loja@farmacia.test', 'smtp.farmacia.test', 587, 'imap.farmacia.test', 993, $2, now(), $3, $4
       FROM branch b JOIN company c ON c.id = b.company_id WHERE b.id = $1
     RETURNING *`,
    [branch.id, Buffer.alloc(40, 5), overrides.fetch ?? true, overrides.send ?? false],
  );
  return row;
}
const account = (client, id) => client.query('SELECT * FROM branch_mail_account WHERE id = $1', [id]).then((r) => r.rows[0]);
const claim = (client, limit = 20) => client.query('SELECT * FROM app.mail_claim_inboxes($1)', [limit]).then((r) => r.rows);
const finish = (client, id, code) => client.query('SELECT app.mail_finish_inbox($1, $2)', [id, code]);
const cursor = (client, id, validity, uid) => client.query('SELECT app.mail_inbox_cursor($1, $2, $3)', [id, validity, uid]);
const importMail = (client, id, data, acceptsTest = false) =>
  client.query('SELECT app.mail_import_invoice($1, $2::jsonb, $3, $4, $5) AS r', [id, JSON.stringify(data), XML, SHA, acceptsTest]).then((r) => r.rows[0].r);
const record = (client, id, uid, outcome, xmlCount, imported, invoiceIds = [], reason = null, validity = '7') =>
  client.query('SELECT app.mail_record_message($1, $2, $3, $4, $5, $6, $7, $8::uuid[], $9)', [
    id, validity, uid, '2026-11-28T10:00:00-03:00', outcome, xmlCount, imported, invoiceIds, reason,
  ]);

describe('rotina de leitura da caixa', () => {
  it('só a rotina de e-mail, sem usuário, chama as funções dela', async () => {
    await asOwner(async (client) => {
      const acc = await mailAccount(client, a.branch1);
      await asPerson(client, a.admin);
      await expectCode(client, () => claim(client), 'FA002');
      await expectCode(client, () => finish(client, acc.id, null), 'FA002');
      await expectCode(client, () => cursor(client, acc.id, '7', 1), 'FA002');
      await expectCode(client, () => importMail(client, acc.id, invoice(a.branch1)), 'FA002');
      await expectCode(client, () => record(client, acc.id, 1, 'ignored', 1, 0), 'FA002');
      await expectCode(client, () => client.query('SELECT app.mail_auth_failed($1, NULL)', [a.branch1.id]), 'FA002');
      // A rotina do download também não.
      await client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dfe', true)");
      await expectCode(client, () => claim(client), 'FA002');
    });
  });

  it('pega a conta com a leitura ligada, com senha e na hora; reserva por 10 minutos; lê de novo em 15', async () => {
    await asOwner(async (client) => {
      const on = await mailAccount(client, a.branch1);
      const off = await mailAccount(client, a.branch2, { fetch: false, send: true });
      await asMail(client);
      const first = await claim(client);
      expect(first.find((row) => row.account_id === on.id)).toMatchObject({
        branch_id: a.branch1.id, address: 'loja@farmacia.test', imap_host: 'imap.farmacia.test', imap_port: 993,
        encrypted_password: Buffer.alloc(40, 5), uid_validity: null, last_uid: '0',
      });
      expect(first.some((row) => row.account_id === off.id)).toBe(false);
      // Reservada: não sai de novo; a reserva vale 10 minutos.
      expect((await claim(client)).some((row) => row.account_id === on.id)).toBe(false);
      const locked = await account(client, on.id);
      expect(locked.inbox_locked_until.getTime() - Date.now()).toBeGreaterThan(9 * 60_000);
      expect(locked.inbox_locked_until.getTime() - Date.now()).toBeLessThan(11 * 60_000);
      await client.query("UPDATE branch_mail_account SET inbox_locked_until = now() - interval '1 second' WHERE id = $1", [on.id]);
      expect((await claim(client)).some((row) => row.account_id === on.id)).toBe(true);
      // Terminou: solta a reserva e lê de novo em 15 minutos.
      await finish(client, on.id, null);
      const done = await account(client, on.id);
      expect(done).toMatchObject({ inbox_locked_until: null, inbox_last_code: null, auth_failed_at: null, inbox_last_run_at: expect.any(Date) });
      expect(done.inbox_next_at.getTime() - Date.now()).toBeGreaterThan(14 * 60_000);
      expect(done.inbox_next_at.getTime() - Date.now()).toBeLessThan(16 * 60_000);
      expect((await claim(client)).some((row) => row.account_id === on.id)).toBe(false);
      // Erro de conexão: guarda o código e tenta em 15 minutos, sem pausa por senha.
      await client.query('UPDATE branch_mail_account SET inbox_next_at = now() WHERE id = $1', [on.id]);
      await claim(client);
      await finish(client, on.id, 'FA626');
      expect(await account(client, on.id)).toMatchObject({ inbox_last_code: 'FA626', auth_failed_at: null });
      await expectCode(client, () => finish(client, on.id, 'erro'), 'FA005');
      // Leitura desligada ou conta apagada não sai.
      await client.query('UPDATE branch_mail_account SET inbox_next_at = now(), inbox_locked_until = NULL, fetch_invoices = false WHERE id = $1', [on.id]);
      expect((await claim(client)).some((row) => row.account_id === on.id)).toBe(false);
      // Ligar a leitura põe a conta na hora.
      await client.query("UPDATE branch_mail_account SET inbox_next_at = now() + interval '1 hour' WHERE id = $1", [on.id]);
      await client.query('UPDATE branch_mail_account SET fetch_invoices = true WHERE id = $1', [on.id]);
      expect((await claim(client)).some((row) => row.account_id === on.id)).toBe(true);
      await client.query('UPDATE branch_mail_account SET inbox_locked_until = NULL, deleted_at = now() WHERE id = $1', [on.id]);
      expect((await claim(client)).some((row) => row.account_id === on.id)).toBe(false);
    });
  });

  it('pega no máximo o limite pedido, entre 1 e 20', async () => {
    await asOwner(async (client) => {
      const one = await mailAccount(client, a.branch1);
      const two = await mailAccount(client, a.branch2);
      await asMail(client);
      const taken = (await claim(client, 0)).filter((row) => [one.id, two.id].includes(row.account_id));
      expect(taken.length).toBeLessThanOrEqual(1);
    });
  });

  it('senha recusada para a conta por 6 horas, também para o envio, até a senha ser trocada ou o teste funcionar', async () => {
    await asOwner(async (client) => {
      const acc = await mailAccount(client, a.branch1, { send: true });
      await asMail(client);
      await claim(client);
      await finish(client, acc.id, 'FA625');
      const paused = await account(client, acc.id);
      expect(paused).toMatchObject({ inbox_last_code: 'FA625', auth_failed_at: expect.any(Date) });
      expect(paused.inbox_next_at.getTime() - Date.now()).toBeGreaterThan(5.9 * 3600_000);
      // Senha nova: a pausa acaba e a leitura volta na hora.
      await client.query('UPDATE branch_mail_account SET encrypted_password = $2 WHERE id = $1', [acc.id, Buffer.alloc(40, 6)]);
      const unpaused = await account(client, acc.id);
      expect(unpaused).toMatchObject({ auth_failed_at: null, inbox_last_code: null });
      expect(unpaused.inbox_next_at.getTime()).toBeLessThanOrEqual(Date.now() + 1000);
      // Pausa de novo; o teste de conexão que funcionou também solta.
      await claim(client);
      await finish(client, acc.id, 'FA625');
      await client.query('UPDATE branch_mail_account SET last_test_at = now(), last_test_ok = false, last_test_code = $2 WHERE id = $1', [acc.id, 'FA625']);
      expect((await account(client, acc.id)).auth_failed_at).not.toBeNull();
      await client.query('UPDATE branch_mail_account SET last_test_at = now() + interval \'1 second\', last_test_ok = true, last_test_code = NULL WHERE id = $1', [acc.id]);
      expect((await account(client, acc.id)).auth_failed_at).toBeNull();
      // Mexer em outra coisa (o envio) não solta nem mexe na posição.
      await finish(client, acc.id, 'FA625');
      await client.query('UPDATE branch_mail_account SET send_corrections = false WHERE id = $1', [acc.id]);
      expect((await account(client, acc.id)).auth_failed_at).not.toBeNull();
    });
  });

  it('a posição da leitura só avança; outra caixa (UIDVALIDITY) ou outro endereço recomeça', async () => {
    await asOwner(async (client) => {
      const acc = await mailAccount(client, a.branch1);
      await asMail(client);
      await cursor(client, acc.id, '7', 10);
      await cursor(client, acc.id, '7', 15);
      await cursor(client, acc.id, '7', 12);
      expect(await account(client, acc.id)).toMatchObject({ inbox_uid_validity: '7', inbox_last_uid: '15' });
      await cursor(client, acc.id, '8', 3);
      expect(await account(client, acc.id)).toMatchObject({ inbox_uid_validity: '8', inbox_last_uid: '3' });
      for (const [validity, uid] of [[null, 1], ['abc', 1], ['8', -1], ['8', null]]) {
        await expectCode(client, () => cursor(client, acc.id, validity, uid), 'FA005');
      }
      expect((await claim(client)).find((row) => row.account_id === acc.id)).toMatchObject({ uid_validity: '8', last_uid: '3' });
      await finish(client, acc.id, null);
      for (const change of ["address = 'outra@farmacia.test'", "imap_host = 'imap2.farmacia.test'", 'imap_port = 143']) {
        await cursor(client, acc.id, '9', 40);
        await client.query("UPDATE branch_mail_account SET inbox_next_at = now() + interval '1 hour' WHERE id = $1", [acc.id]);
        await client.query(`UPDATE branch_mail_account SET ${change} WHERE id = $1`, [acc.id]);
        const reset = await account(client, acc.id);
        expect(reset).toMatchObject({ inbox_uid_validity: null, inbox_last_uid: '0' });
        expect(reset.inbox_next_at.getTime()).toBeLessThanOrEqual(Date.now() + 1000);
      }
      // O servidor de envio não é a caixa: a posição fica.
      await cursor(client, acc.id, '9', 40);
      await client.query("UPDATE branch_mail_account SET smtp_host = 'smtp2.farmacia.test' WHERE id = $1", [acc.id]);
      expect(await account(client, acc.id)).toMatchObject({ inbox_uid_validity: '9', inbox_last_uid: '40' });
    });
  });
});

describe('nota que chega pelo e-mail', () => {
  const arrivals = (client, id) => client.query(
    "SELECT detail FROM purchase_invoice_audit WHERE invoice_id = $1 AND kind = 'arrived' ORDER BY occurred_at, id", [id],
  ).then((r) => r.rows.map((row) => row.detail));

  it('entra com origem e-mail, esperando a confirmação; a repetida ganha a chegada; outra filial e outra rede ficam de fora', async () => {
    await asOwner(async (client) => {
      const acc = await mailAccount(client, a.branch1);
      await asMail(client);
      const data = invoice(a.branch1);
      const first = await importMail(client, acc.id, data);
      expect(first).toMatchObject({ id: expect.any(String), duplicate: false });
      const stored = (await client.query('SELECT branch_id, source, confirmation, confirmation_required, status FROM purchase_invoice WHERE id = $1', [first.id])).rows[0];
      expect(stored).toEqual({ branch_id: a.branch1.id, source: 'email', confirmation: 'pending', confirmation_required: true, status: 'review' });
      expect(await arrivals(client, first.id)).toEqual([{ source: 'email', first: true }]);
      expect(await importMail(client, acc.id, data)).toEqual({ id: first.id, duplicate: true });
      expect(await arrivals(client, first.id)).toEqual([{ source: 'email', first: true }, { source: 'email', first: false }]);
      // A nota de outra filial da rede, a de fora da rede e a do ambiente de teste não entram.
      await expectCode(client, () => importMail(client, acc.id, invoice(a.branch2)), 'FA649');
      await expectCode(client, () => importMail(client, acc.id, invoice(b.branch1)), 'FA927');
      await expectCode(client, () => importMail(client, acc.id, invoice(a.branch1, { environment: 2 })), 'FA928');
      // Fora da produção a do ambiente de teste entra, sem exigir a confirmação.
      const test = await importMail(client, acc.id, invoice(a.branch1, { environment: 2 }), true);
      expect((await client.query('SELECT confirmation_required FROM purchase_invoice WHERE id = $1', [test.id])).rows[0].confirmation_required).toBe(false);
      // Conta que não existe (ou apagada).
      await expectCode(client, () => importMail(client, a.branch1.id, invoice(a.branch1)), 'FA006');
    });
  });

  it('o resumo que já tinha chegado pela Sefaz confirma a nota do e-mail', async () => {
    await asOwner(async (client) => {
      const acc = await mailAccount(client, a.branch1);
      const data = invoice(a.branch1);
      await client.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'dfe', true)");
      await client.query('SELECT app.dfe_record_summary($1, $2::jsonb)', [a.branch1.id, JSON.stringify({
        accessKey: data.accessKey, emitterDocument: data.emitter.cnpj, emitterName: data.emitter.legalName, issuedAt: data.issuedAt,
        operationType: 1, total: '21.00', digest: data.digest, protocolNumber: data.protocolNumber, situation: 1,
      })]);
      await asMail(client);
      const { id } = await importMail(client, acc.id, data);
      expect((await client.query('SELECT confirmation FROM purchase_invoice WHERE id = $1', [id])).rows[0].confirmation).toBe('confirmed');
    });
  });
});

describe('mensagens lidas', () => {
  it('cada mensagem fica uma vez; a tela do e-mail mostra as últimas, a leitura e se o download confirma', async () => {
    await asOwner(async (client) => {
      const acc = await mailAccount(client, a.branch1);
      await asMail(client);
      const { id: invoiceId } = await importMail(client, acc.id, invoice(a.branch1));
      await record(client, acc.id, 5, 'imported', 2, 1, [invoiceId], 'FA649');
      await record(client, acc.id, 5, 'ignored', 9, 0);
      await record(client, acc.id, 6, 'problem', 0, 0, [], 'FA650');
      await record(client, acc.id, 5, 'ignored', 1, 0, [], null, '8');
      // Mensagem da caixa de outra filial não aparece nesta.
      const other = await mailAccount(client, a.branch2);
      await record(client, other.id, 99, 'problem', 0, 0, [], 'FA651');
      const rows = (await client.query('SELECT uid_validity, uid, outcome, xml_count, imported_count, invoice_ids, reason_code, branch_id FROM branch_mail_message WHERE account_id = $1 ORDER BY uid_validity, uid', [acc.id])).rows;
      expect(rows).toEqual([
        { uid_validity: '7', uid: '5', outcome: 'imported', xml_count: 2, imported_count: 1, invoice_ids: [invoiceId], reason_code: 'FA649', branch_id: a.branch1.id },
        { uid_validity: '7', uid: '6', outcome: 'problem', xml_count: 0, imported_count: 0, invoice_ids: [], reason_code: 'FA650', branch_id: a.branch1.id },
        { uid_validity: '8', uid: '5', outcome: 'ignored', xml_count: 1, imported_count: 0, invoice_ids: [], reason_code: null, branch_id: a.branch1.id },
      ]);
      await finish(client, acc.id, 'FA626');
      await asPerson(client, a.admin);
      const view = (await client.query('SELECT app.branch_mail_accounts() AS x')).rows[0].x.find((row) => row.branch_id === a.branch1.id);
      expect(view.dfe_enabled).toBe(false);
      expect(view.account).toMatchObject({ inbox_last_code: 'FA626', inbox_last_run_at: expect.any(String), auth_failed_at: null, inbox_next_at: expect.any(String) });
      expect(view.messages.map((m) => m.outcome)).toEqual(['ignored', 'problem', 'imported']);
      expect(view.messages[2]).toMatchObject({ xml_count: 2, imported_count: 1, invoice_ids: [invoiceId], reason_code: 'FA649', received_at: expect.any(String), read_at: expect.any(String) });
      expect(JSON.stringify(view)).not.toMatch(/encrypted|uid_validity/);
      // Download da Sefaz ligado na filial: a tela sabe que a nota do e-mail vai ser confirmada.
      await client.query('INSERT INTO branch_dfe_sync (economic_group_id, branch_id, enabled) VALUES ($1, $2, true)', [a.group.id, a.branch1.id]);
      expect((await client.query('SELECT app.branch_mail_accounts() AS x')).rows[0].x.find((row) => row.branch_id === a.branch1.id).dfe_enabled).toBe(true);
      // Quem não cuida do e-mail não vê; outro grupo não vê a filial daqui.
      await asPerson(client, a.oneBranchUser);
      await expectCode(client, () => client.query('SELECT app.branch_mail_accounts()'), 'FA002');
      await asPerson(client, b.admin);
      expect((await client.query('SELECT app.branch_mail_accounts() AS x')).rows[0].x.some((row) => row.branch_id === a.branch1.id)).toBe(false);
    });
  });

  it('as regras de cada coluna barram dado inválido e a linha não muda depois de gravada', async () => {
    await asOwner(async (client) => {
      const acc = await mailAccount(client, a.branch1);
      const insert = (extra) => client.query(
        `INSERT INTO branch_mail_message (economic_group_id, branch_id, account_id, uid_validity, uid, outcome, xml_count, imported_count, invoice_ids, reason_code)
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10) RETURNING id`,
        [a.group.id, a.branch1.id, acc.id, extra.validity ?? '7', extra.uid ?? randomInt(1, 1e9), extra.outcome ?? 'ignored',
          extra.xml ?? 1, extra.imported ?? 0, extra.ids ?? [], extra.reason ?? null],
      );
      const fails = async (extra, constraint) => {
        await client.query('SAVEPOINT s');
        await expect(insert(extra)).rejects.toMatchObject({ constraint });
        await client.query('ROLLBACK TO s');
      };
      await fails({ validity: 'x' }, 'branch_mail_message_uid_validity_check');
      await fails({ uid: 0 }, 'branch_mail_message_uid_check');
      await fails({ outcome: 'other' }, 'branch_mail_message_outcome_check');
      await fails({ xml: 1001 }, 'branch_mail_message_xml_count_check');
      await fails({ xml: 1, imported: 2, outcome: 'imported' }, 'branch_mail_message_imported_count_check');
      await fails({ reason: 'erro' }, 'branch_mail_message_reason_code_check');
      await fails({ outcome: 'imported', imported: 0 }, 'branch_mail_message_outcome_count_check');
      await fails({ outcome: 'ignored', imported: 1 }, 'branch_mail_message_outcome_count_check');
      const { rows: [row] } = await insert({ uid: 77 });
      await fails({ uid: 77 }, 'branch_mail_message_uid_key');
      await client.query('SAVEPOINT s');
      await expect(client.query("UPDATE branch_mail_message SET outcome = 'problem' WHERE id = $1", [row.id])).rejects.toSatisfy(hasCode('FA104'));
      await client.query('ROLLBACK TO s');
      for (const [column, value] of [['inbox_uid_validity', 'x'], ['inbox_last_uid', -1], ['inbox_last_code', 'erro']]) {
        await client.query('SAVEPOINT s');
        await expect(client.query(`UPDATE branch_mail_account SET ${column} = $2 WHERE id = $1`, [acc.id, value]))
          .rejects.toMatchObject({ constraint: `branch_mail_account_${column}_check` });
        await client.query('ROLLBACK TO s');
      }
    });
  });
});
