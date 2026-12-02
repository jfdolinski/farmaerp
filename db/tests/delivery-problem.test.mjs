import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Problema da entrega contado pelo Flow (delivery.problem) e a correção do endereço pelo caixa.
let a;
let b;
let product;
let operator;
let session;
let key;

const tag = () => randomBytes(4).toString('hex');
let clockMs = Date.now();
function uuidV7() {
  clockMs += 1;
  const bytes = randomBytes(16);
  bytes.writeUIntBE(clockMs, 0, 6);
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = bytes.toString('hex');
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
const iso = (offset = 0) => new Date(Date.now() + offset * 1000).toISOString();

async function run(setup, fn) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
    const result = await fn(client);
    await client.query('COMMIT');
    return result;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const asUser = (user, fn) => run((c) => setUser(c, user.id), fn);
const asTerminal = (fn, terminal = a.terminal1) => run((c) => setTerminal(c, terminal.id), fn);
const asWorker = (fn, worker = 'flow') =>
  run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', $1, true)", [worker]), fn);
let sequence = 0;
const push = (entries) => asTerminal(async (c) => (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [
  JSON.stringify(entries.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence: Date.now() * 1000 + sequence, kind, payload };
  })),
])).rows[0].r.results);
let saleNumber = 700000 + randomInt(90000);

/** Venda com entrega já enviada ao Flow (número FE-…). */
async function sentDelivery() {
  saleNumber += 1;
  const id = uuidV7();
  await push([
    ['sale', {
      id, number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, seller_id: null, quote_id: null,
      sold_at: iso(), fiscal_model: '65', items: [{ id: uuidV7(), line: 1, product_id: product.id, quantity: 1, unit_price: 10, discount: 0, total: 10 }],
      payments: [{ id: uuidV7(), method: 'pix', amount: 10, change: 0 }], subtotal: 10, discount_total: 0, total: 10,
    }],
    ['sale_delivery', { sale_id: id, address: 'Avenida Fredolin Wolf - Pilarzinho - Curitiba/PR', contact_name: 'Joana', reference: 'Portão azul' }],
  ]);
  const flowId = `FE-${randomInt(1e6)}`;
  const { rows } = await ownerPool.query(
    "UPDATE sale_delivery SET status = 'sent', sent_at = now(), external_id = $2 WHERE sale_id = $1 RETURNING id", [id, flowId],
  );
  return { saleId: id, deliveryId: rows[0].id, flowId };
}
const problem = (deliveryId, flowId, value, at = iso(), branch = a.branch1.id, worker) => asWorker(
  async (c) => (await c.query('SELECT app.flow_delivery_problem($1, $2, $3, $4, $5::jsonb) AS r', [branch, deliveryId, flowId, at, JSON.stringify(value)])).rows[0].r,
  worker,
);
const row = async (deliveryId) => (await ownerPool.query('SELECT * FROM sale_delivery WHERE id = $1', [deliveryId])).rows[0];
const notFound = {
  code: 'ADDRESS_NOT_FOUND', fixed_in: 'farmaerp', message: 'O endereço do cliente não foi encontrado no mapa.',
  fix: 'Confira a rua, o número (ou S/N), o bairro, a cidade, a UF e o CEP.',
};
const target = (deliveryId, user = a.admin, terminal) =>
  asTerminal(async (c) => (await c.query('SELECT * FROM app.pdv_delivery_address_target($1, $2)', [user.id, deliveryId])).rows[0], terminal);
const corrected = (deliveryId, address, reference, outcome = 'sent', user = a.admin, terminal) => asTerminal(
  (c) => c.query('SELECT app.pdv_delivery_address_corrected($1, $2, $3, $4, $5)', [user.id, deliveryId, address, reference, outcome]), terminal,
);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const id = await asUser(a.admin, async (c) => {
    const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${tag()}`, barcode: gtin() })]);
    await c.query('SELECT app.set_product_price($1, NULL, $2, NULL)', [rows[0].id, 10]);
    return rows[0].id;
  });
  product = { id };
  operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${tag()}`])).rows[0];
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'Operador de caixa'", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [operator.id, role.id]);
  session = uuidV7();
  await push([['cash_session_open', { id: session, operator_id: operator.id, opened_at: iso(), opening_float: 0 }]]);
  key = randomBytes(48);
  await asUser(a.admin, (c) => c.query('SELECT app.set_branch_flow_key($1, $2, $3)', [a.branch1.id, key, 'flw_problema']));
});
afterAll(closePools);

describe('aviso delivery.problem', () => {
  it('grava e apaga o problema; aviso mais antigo não muda; aparece no caixa e na venda', async () => {
    const d = await sentDelivery();
    const at = iso(-60);
    expect(await problem(d.deliveryId, d.flowId, notFound, at)).toBe(true);
    expect(await row(d.deliveryId)).toMatchObject({
      problem_code: 'ADDRESS_NOT_FOUND', problem_fixed_in: 'farmaerp', problem_message: notFound.message, problem_fix: notFound.fix, problem_detail: null,
    });
    const list = await asTerminal(async (c) => (await c.query('SELECT app.pdv_deliveries() AS r')).rows[0].r);
    const shown = list.deliveries.find((x) => x.id === d.deliveryId);
    expect(shown.problem).toMatchObject({ code: 'ADDRESS_NOT_FOUND', fixed_in: 'farmaerp', message: notFound.message, fix: notFound.fix, detail: null });
    expect(shown).toHaveProperty('customer_id', null);
    const detail = await asUser(a.admin, async (c) => (await c.query('SELECT app.sale_delivery_detail($1) AS r', [d.saleId])).rows[0].r);
    expect(detail.problem).toMatchObject({ code: 'ADDRESS_NOT_FOUND', fixed_in: 'farmaerp' });
    expect(detail.address_changes).toEqual([]);
    // Mais antigo que o último: nada muda.
    expect(await problem(d.deliveryId, d.flowId, null, iso(-120))).toBe(true);
    expect((await row(d.deliveryId)).problem_code).toBe('ADDRESS_NOT_FOUND');
    // Voltou a andar: o aviso sai.
    expect(await problem(d.deliveryId, d.flowId, null, iso(-30))).toBe(true);
    expect(await row(d.deliveryId)).toMatchObject({ problem_code: null, problem_fixed_in: null, problem_message: null, problem_fix: null });
    expect((await asTerminal(async (c) => (await c.query('SELECT app.pdv_deliveries() AS r')).rows[0].r)).deliveries.find((x) => x.id === d.deliveryId).problem).toBeNull();
  });

  it('a correção é da loja no Flow quando diz; código desconhecido sem fixed_in fica com o Flow', async () => {
    const d = await sentDelivery();
    await problem(d.deliveryId, d.flowId, { code: 'CALL_FAILED', fixed_in: 'flow', message: 'Não deu para chamar o entregador.', detail: 'Sem entregador livre' });
    expect(await row(d.deliveryId)).toMatchObject({ problem_fixed_in: 'flow', problem_detail: 'Sem entregador livre', problem_fix: null });
    await problem(d.deliveryId, d.flowId, { code: 'NOVO_PROBLEMA', message: 'Outro problema.' }, iso(1));
    expect((await row(d.deliveryId)).problem_fixed_in).toBe('flow');
    await problem(d.deliveryId, d.flowId, { code: 'ADDRESS_NOT_FOUND', message: 'Endereço não achado.' }, iso(2));
    expect((await row(d.deliveryId)).problem_fixed_in).toBe('farmaerp');
  });

  it('entrega de outra filial, outro número do Flow ou desconhecida: não acha; fora do formato ou fora da rotina: recusa', async () => {
    const d = await sentDelivery();
    expect(await problem(d.deliveryId, 'FE-0', notFound)).toBe(false);
    expect(await problem(d.deliveryId, d.flowId, notFound, iso(), a.branch2.id)).toBe(false);
    expect(await problem(uuidV7(), d.flowId, notFound)).toBe(false);
    for (const bad of [
      'texto', [notFound], { ...notFound, code: 'minusculo' }, { ...notFound, code: null }, { ...notFound, message: ' ' },
      { ...notFound, message: 'x'.repeat(501) }, { ...notFound, fix: 'x'.repeat(1001) }, { ...notFound, detail: 'x'.repeat(301) },
      { ...notFound, fixed_in: 'loja' },
    ]) {
      await expect(problem(d.deliveryId, d.flowId, bad), JSON.stringify(bad).slice(0, 60)).rejects.toSatisfy(hasCode('FA673'));
    }
    await expect(problem(d.deliveryId, d.flowId, notFound, new Date(Date.now() + 3 * 86400000).toISOString())).rejects.toSatisfy(hasCode('FA673'));
    await expect(problem(d.deliveryId, d.flowId, notFound, null)).rejects.toSatisfy(hasCode('FA673'));
    await expect(problem(d.deliveryId, d.flowId, notFound, iso(), a.branch1.id, 'outro')).rejects.toSatisfy(hasCode('FA002'));
    expect((await row(d.deliveryId)).problem_code).toBeNull();
  });
});

describe('corrigir endereço', () => {
  it('só com o problema de endereço; traz o número do Flow, o CNPJ e a chave da filial', async () => {
    const d = await sentDelivery();
    await expect(target(d.deliveryId)).rejects.toSatisfy(hasCode('FA011'));
    await problem(d.deliveryId, d.flowId, { code: 'CALL_FAILED', fixed_in: 'flow', message: 'Falhou.' });
    await expect(target(d.deliveryId)).rejects.toSatisfy(hasCode('FA011'));
    await problem(d.deliveryId, d.flowId, notFound, iso(1));
    const found = await target(d.deliveryId);
    const cnpj = (await ownerPool.query('SELECT cnpj FROM branch WHERE id = $1', [a.branch1.id])).rows[0].cnpj;
    expect([found.out_branch_id, found.out_flow_id, found.out_cnpj]).toEqual([a.branch1.id, d.flowId, cnpj]);
    expect(Buffer.compare(found.out_key, key)).toBe(0);
    await expect(target(d.deliveryId, a.admin, a.terminal2)).rejects.toSatisfy(hasCode('FA006'));
    await expect(target(d.deliveryId, b.admin)).rejects.toSatisfy(hasCode('FA002'));
    await expect(target(uuidV7())).rejects.toSatisfy(hasCode('FA006'));
  });

  it('aceito pelo Flow: endereço e referência novos, aviso sai, histórico guardado e visto na venda', async () => {
    const d = await sentDelivery();
    await problem(d.deliveryId, d.flowId, notFound);
    await expect(corrected(d.deliveryId, 'Rua', null)).rejects.toSatisfy(hasCode('FA012'));
    await expect(corrected(d.deliveryId, 'x'.repeat(301), null)).rejects.toSatisfy(hasCode('FA012'));
    await expect(corrected(d.deliveryId, 'Rua A, 10, Curitiba, PR', 'x'.repeat(201))).rejects.toSatisfy(hasCode('FA012'));
    await expect(corrected(d.deliveryId, 'Rua A, 10, Curitiba, PR', null, 'talvez')).rejects.toSatisfy(hasCode('FA012'));
    await expect(corrected(d.deliveryId, 'Rua A, 10, Curitiba, PR', null, 'sent', a.admin, a.terminal2)).rejects.toSatisfy(hasCode('FA006'));
    const address = 'Avenida Fredolin Wolf, 1234, Pilarzinho, Curitiba, PR, 82115-000';
    await corrected(d.deliveryId, `  ${address} `, ' Apto 12. Ref.: Portão azul ');
    expect(await row(d.deliveryId)).toMatchObject({ address, reference: 'Apto 12. Ref.: Portão azul', problem_code: null, problem_fixed_in: null });
    const detail = await asUser(a.admin, async (c) => (await c.query('SELECT app.sale_delivery_detail($1) AS r', [d.saleId])).rows[0].r);
    expect(detail.address_changes).toEqual([{
      old_address: 'Avenida Fredolin Wolf - Pilarzinho - Curitiba/PR', new_address: address, outcome: 'sent', by: a.admin.name, at: expect.any(String),
    }]);
    expect(detail.reference).toBe('Apto 12. Ref.: Portão azul');
    // A loja já tinha chamado o entregador: guarda o endereço e o resultado.
    await corrected(d.deliveryId, 'Rua B, 20, Curitiba, PR', null, 'already_assigned');
    expect((await row(d.deliveryId)).reference).toBeNull();
    const history = (await ownerPool.query('SELECT outcome, old_reference, new_reference FROM sale_delivery_address_change WHERE sale_delivery_id = $1 ORDER BY created_at', [d.deliveryId])).rows;
    expect(history).toEqual([
      { outcome: 'sent', old_reference: 'Portão azul', new_reference: 'Apto 12. Ref.: Portão azul' },
      { outcome: 'already_assigned', old_reference: 'Apto 12. Ref.: Portão azul', new_reference: null },
    ]);
    // O histórico não muda; outro grupo não vê.
    await expect(ownerPool.query("UPDATE sale_delivery_address_change SET outcome = 'sent' WHERE sale_delivery_id = $1", [d.deliveryId]))
      .rejects.toSatisfy(hasCode('FA107'));
    expect(await asUser(b.admin, async (c) => (await c.query('SELECT count(*)::int AS n FROM v_sale_delivery_address_change WHERE sale_delivery_id = $1', [d.deliveryId])).rows[0].n)).toBe(0);
    expect(await asUser(a.admin, async (c) => (await c.query('SELECT count(*)::int AS n FROM v_sale_delivery_address_change WHERE sale_delivery_id = $1', [d.deliveryId])).rows[0].n)).toBe(2);
  });
});
