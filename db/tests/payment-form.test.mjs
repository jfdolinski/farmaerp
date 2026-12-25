import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, openTransactionsDone, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Formas de pagamento: cadastro na retaguarda (com histórico), formas padrão em todo grupo, descida
// para os caixas e a forma usada gravada no pagamento da venda que sobe do caixa.
let a;
let b;
let operator;
let session;

const tag = () => randomBytes(3).toString('hex');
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

async function committed(setup, fn) {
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
const asUser = (user, sql, params = []) => committed((c) => setUser(c, user.id), async (c) => (await c.query(sql, params)).rows);
const save = (user, data, id = null) =>
  asUser(user, 'SELECT app.save_payment_form($1, $2::jsonb) AS id', [id, JSON.stringify(data)]).then((r) => r[0].id);
const list = (user, inactive = false) => asUser(user, 'SELECT * FROM app.list_payment_forms($1)', [inactive]);
const history = (user, id) => asUser(user, 'SELECT * FROM app.payment_form_history($1)', [id]);
const row = async (id) => (await ownerPool.query('SELECT * FROM payment_form WHERE id = $1', [id])).rows[0];

let sequence = 0;
const push = (terminal, entries) => committed((c) => setTerminal(c, terminal.id), async (c) => (await c.query('SELECT app.pdv_push($1::jsonb) AS r', [
  JSON.stringify(entries.map(([kind, payload]) => {
    sequence += 1;
    return { id: uuidV7(), sequence: Date.now() * 1000 + sequence, kind, payload };
  })),
])).rows[0].r.results);

async function pull(terminal, cursor = null, wait = true) {
  // Descida incremental: espera as transações abertas, que seguram o cursor (wait = false: desce já).
  if (cursor !== null && wait) await openTransactionsDone();
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setTerminal(client, terminal.id);
    const { rows } = await client.query('SELECT app.pdv_pull($1, NULL, NULL, 5000) AS r', [cursor]);
    return rows[0].r;
  } finally {
    await client.query('ROLLBACK');
    client.release();
  }
}
const formsIn = (page) => new Map(page.items.filter((i) => i.type === 'payment_form').map((i) => [i.id, i.data]));

let product;
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
let saleNumber = 800000 + randomInt(90000);
function sale(payment) {
  saleNumber += 1;
  return {
    id: uuidV7(), number: saleNumber, cash_session_id: session, operator_id: operator.id, customer_id: null, seller_id: null,
    quote_id: null, sold_at: new Date().toISOString(), fiscal_model: '65',
    items: [{ id: uuidV7(), line: 1, product_id: product, quantity: 1, unit_price: 10, discount: 0, total: 10 }],
    payments: [{ id: uuidV7(), amount: 10, ...payment }], subtotal: 10, discount_total: 0, total: 10,
  };
}
const paymentOf = async (saleId) => (await ownerPool.query('SELECT method, payment_form_id FROM sale_payment WHERE sale_id = $1', [saleId])).rows[0];
const defaults = async (groupId) => (await ownerPool.query(
  'SELECT name, kind, position FROM payment_form WHERE economic_group_id = $1 AND deleted_at IS NULL ORDER BY position', [groupId],
)).rows;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  operator = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${tag()}`])).rows[0];
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [operator.id, a.branch1.id]);
  const role = (await ownerPool.query("SELECT id FROM role WHERE economic_group_id = $1 AND name = 'OPERADOR DE CAIXA'", [a.group.id])).rows[0];
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, NULL)', [operator.id, role.id]);
  session = uuidV7();
  const [opened] = await push(a.terminal1, [['cash_session_open', { id: session, operator_id: operator.id, opened_at: new Date().toISOString(), opening_float: 100 }]]);
  expect(opened.status).toBe('applied');
  product = (await asUser(a.admin, 'SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto forma ${tag()}`, barcode: gtin() })]))[0].id;
  await asUser(a.admin, 'SELECT app.set_product_price($1, NULL, 10, NULL)', [product]);
});
afterAll(closePools);

describe('formas padrão', () => {
  it('todo grupo começa com uma forma de cada tipo, na ordem do caixa', async () => {
    const expected = [
      { name: 'DINHEIRO', kind: 'cash', position: 10 }, { name: 'CARTÃO DE CRÉDITO', kind: 'credit_card', position: 20 },
      { name: 'CARTÃO DE DÉBITO', kind: 'debit_card', position: 30 }, { name: 'PIX', kind: 'pix', position: 40 },
      { name: 'CONVÊNIO', kind: 'agreement', position: 50 }, { name: 'CRÉDITO DE DEVOLUÇÃO', kind: 'return_credit', position: 60 },
      { name: 'CREDIÁRIO', kind: 'store_credit', position: 70 }, { name: 'CASHBACK', kind: 'cashback', position: 80 },
    ];
    expect(await defaults(a.group.id)).toEqual(expected);
    expect(await defaults(b.group.id)).toEqual(expected);
    // Rodar de novo não duplica.
    await ownerPool.query('SELECT app.create_default_payment_forms($1)', [a.group.id]);
    expect(await defaults(a.group.id)).toHaveLength(8);
  });
});

describe('cadastro na retaguarda', () => {
  it('inclui e altera com a permissão; guarda o histórico; repetido e inválido são recusados', async () => {
    const name = `Crédito Visa ${tag()}`;
    const data = { name: `  ${name} `, kind: 'credit_card', card_brand: 'Visa', asks_authorization: true, fee_percent: 3.5, settlement_days: 30, position: 21 };
    await expect(save(a.oneBranchUser, data)).rejects.toSatisfy(hasCode('FA002'));
    const id = await save(a.admin, data);
    expect(await row(id)).toMatchObject({
      name: name.toUpperCase(), kind: 'credit_card', card_brand: 'Visa', asks_authorization: true, fee_percent: '3.50', settlement_days: 30, position: 21, active: true,
    });
    // Mesmo nome (sem diferença de maiúsculas) no grupo: repetido. Outro grupo pode.
    await expect(save(a.admin, { ...data, name: name.toUpperCase() })).rejects.toSatisfy(hasCode('FA016'));
    await save(b.admin, data);
    for (const bad of [
      { ...data, name: 'X' }, { ...data, name: 'x'.repeat(41) }, { ...data, kind: 'boleto' }, { ...data, kind: undefined },
      { ...data, kind: 'cash' }, // bandeira só no cartão
      { ...data, kind: 'cash', card_brand: null }, // autorização só no cartão ou PIX
      { ...data, card_brand: 'V' }, { ...data, fee_percent: 100 }, { ...data, fee_percent: -1 }, { ...data, fee_percent: '3' },
      { ...data, settlement_days: 366 }, { ...data, settlement_days: 1.5 }, { ...data, position: 1000 }, { ...data, position: -1 },
      { ...data, active: 'sim' }, { ...data, asks_authorization: 'sim' },
    ]) {
      await expect(save(a.admin, { ...bad, name: bad.name ?? `Forma ${tag()}` }), JSON.stringify(bad)).rejects.toSatisfy(hasCode('FA017'));
    }
    await expect(asUser(a.admin, 'SELECT app.save_payment_form(NULL, $1::jsonb)', ['[]'])).rejects.toSatisfy(hasCode('FA017'));
    // PIX pode pedir a autorização (código da transação).
    await save(a.admin, { name: `PIX maquininha ${tag()}`, kind: 'pix', asks_authorization: true });

    // Alteração: sem bandeira; sem 'active', fica como estava; desativar e ativar ficam no histórico.
    await save(a.admin, { ...data, name, card_brand: '', asks_authorization: false }, id);
    expect(await row(id)).toMatchObject({ card_brand: null, asks_authorization: false, active: true });
    await save(a.admin, { ...data, name, active: false }, id);
    await save(a.admin, { ...data, name }, id);
    expect((await row(id)).active).toBe(false);
    await save(a.admin, { ...data, name, active: true }, id);
    const events = await history(a.admin, id);
    expect(events.map((e) => e.kind)).toEqual(['activated', 'changed', 'deactivated', 'changed', 'created']);
    expect(events[4]).toMatchObject({ user_name: a.admin.name, data: expect.objectContaining({ name: name.toUpperCase(), card_brand: 'Visa', fee_percent: 3.5 }) });
    await expect(save(b.admin, data, id)).rejects.toSatisfy(hasCode('FA006'));
    await expect(history(a.oneBranchUser, id)).rejects.toSatisfy(hasCode('FA002'));
    expect(await history(b.admin, id)).toEqual([]);
  });

  it('lista do grupo na ordem do caixa; inativa só quando pedida', async () => {
    const id = await save(a.admin, { name: `Vale ${tag()}`, kind: 'cash', position: 5 });
    const inactive = await save(a.admin, { name: `Antiga ${tag()}`, kind: 'pix', position: 6, active: false });
    const forms = await list(a.admin);
    expect(forms.findIndex((f) => f.id === id)).toBeLessThan(forms.findIndex((f) => f.position === 10));
    expect(forms.find((f) => f.id === id)).toMatchObject({ id, kind: 'cash', position: 5, used: false, can_manage: true });
    expect(forms.map((f) => f.id)).not.toContain(inactive);
    expect((await list(a.admin, true)).map((f) => f.id)).toContain(inactive);
    expect((await list(b.admin)).map((f) => f.id)).not.toContain(id);
    // Leitura direta também fica no grupo (RLS).
    expect(await asUser(b.admin, 'SELECT id FROM v_payment_form WHERE id = $1', [id])).toEqual([]);
    await expect(list(a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
  });

  it('não apaga: desativa; o histórico não muda; a API não grava direto', async () => {
    const id = await save(a.admin, { name: `Apagar ${tag()}`, kind: 'pix' });
    await expect(ownerPool.query('UPDATE payment_form SET deleted_at = now() WHERE id = $1', [id])).rejects.toSatisfy(hasCode('FA019'));
    await expect(ownerPool.query("UPDATE payment_form_event SET data = '{}' WHERE payment_form_id = $1", [id])).rejects.toThrow();
    await expect(ownerPool.query('UPDATE payment_form_event SET deleted_at = now() WHERE payment_form_id = $1', [id])).rejects.toThrow();
    await expect(asUser(a.admin, "INSERT INTO payment_form (economic_group_id, name, kind) VALUES ($1, 'Direta', 'cash')", [a.group.id]))
      .rejects.toThrow();
  });
});

describe('caixa', () => {
  it('desce para os caixas do grupo; mudança e inativação descem de novo', async () => {
    const id = await save(a.admin, { name: `Débito Elo ${tag()}`, kind: 'debit_card', card_brand: 'Elo', position: 31 });
    const first = await pull(a.terminal1);
    expect(formsIn(first).get(id)).toEqual({ name: expect.stringContaining('DÉBITO ELO'), kind: 'debit_card', card_brand: 'Elo', asks_authorization: false, position: 31, auto_print_check_coupon: false, receipt_print: 'automatic', in_cash_closing: true });
    // As 8 padrão descem na carga inicial.
    const standard = ['DINHEIRO', 'CARTÃO DE CRÉDITO', 'CARTÃO DE DÉBITO', 'PIX', 'CONVÊNIO', 'CRÉDITO DE DEVOLUÇÃO', 'CREDIÁRIO', 'CASHBACK'];
    expect([...formsIn(first).values()].filter((f) => standard.includes(f.name)).map((f) => f.name).sort()).toEqual([...standard].sort());
    expect(formsIn(await pull(b.terminal1)).has(id)).toBe(false);

    const name = (await row(id)).name;
    await save(a.admin, { name, kind: 'debit_card', card_brand: 'Elo', position: 31, active: false }, id);
    const step = await pull(a.terminal1, first.until);
    expect(formsIn(step).has(id)).toBe(true);
    expect(formsIn(step).get(id)).toBeNull();
    // Na carga inicial, a inativa não desce.
    expect(formsIn(await pull(a.terminal2)).has(id)).toBe(false);
  });

  it('a venda grava a forma usada; de outro grupo, de outro tipo ou ausente fica nula sem recusar a venda', async () => {
    const visa = await save(a.admin, { name: `Visa venda ${tag()}`, kind: 'credit_card', card_brand: 'Visa' });
    const other = await save(b.admin, { name: `Visa B ${tag()}`, kind: 'credit_card' });
    const cases = [
      [{ method: 'credit_card', payment_form_id: visa }, visa],
      [{ method: 'debit_card', payment_form_id: visa }, null],
      [{ method: 'credit_card', payment_form_id: other }, null],
      [{ method: 'cash' }, null],
    ];
    for (const [payment, expected] of cases) {
      const s = sale(payment);
      const [result] = await push(a.terminal1, [['sale', s]]);
      expect(result, JSON.stringify(payment)).toMatchObject({ status: 'applied' });
      expect(await paymentOf(s.id)).toEqual({ method: payment.method, payment_form_id: expected });
    }
    // Id fora do formato: venda inconsistente.
    const [bad] = await push(a.terminal1, [['sale', sale({ method: 'cash', payment_form_id: 'nada' })]]);
    expect(bad).toMatchObject({ status: 'conflict', code: 'FA962' });

    // Usada numa venda: aparece como usada e o tipo não muda mais (nome e taxa mudam).
    expect((await list(a.admin)).find((f) => f.id === visa).used).toBe(true);
    const name = (await row(visa)).name;
    await expect(save(a.admin, { name, kind: 'debit_card' }, visa)).rejects.toSatisfy(hasCode('FA018'));
    await save(a.admin, { name, kind: 'credit_card', fee_percent: 2 }, visa);
    expect((await row(visa)).fee_percent).toBe('2.00');
    // Antes de usar, o tipo muda.
    const unused = await save(a.admin, { name: `Sem uso ${tag()}`, kind: 'credit_card' });
    await save(a.admin, { name: (await row(unused)).name, kind: 'debit_card' }, unused);
    expect((await row(unused)).kind).toBe('debit_card');
  });
});

// CPF fictício com os dígitos certos (nunca um CPF real).
function cpf() {
  const base = Array.from({ length: 9 }, () => randomInt(10));
  if (new Set(base).size === 1) base[0] = (base[0] + 1) % 10;
  const digit = (digits) => {
    const rest = (digits.reduce((sum, d, i) => sum + d * (digits.length + 1 - i), 0) * 10) % 11;
    return rest === 10 ? 0 : rest;
  };
  const first = digit(base);
  return [...base, first, digit([...base, first])].join('');
}

describe('Pix por QR Code, por filial', () => {
  const account = (extra = {}) => ({ branch_id: null, pix_key: 'Loja@Exemplo.test', pix_name: 'Farmácia São João', pix_city: 'Curitiba', ...extra });
  const pix = (accounts = [account()], extra = {}) => ({ name: `Pix QR ${tag()}`, kind: 'pix', pix: accounts, ...extra });
  const accountsOf = async (id) => (await ownerPool.query(
    'SELECT branch_id, pix_key, pix_name, pix_city, deleted_at IS NOT NULL AS removed FROM payment_form_pix WHERE payment_form_id = $1 ORDER BY id', [id],
  )).rows;

  it('guarda a conta padrão e as das filiais, limpas; lista e histórico trazem as contas com a filial', async () => {
    const id = await save(a.admin, pix([account(), account({ branch_id: a.branch2.id, pix_key: '+55 (41) 99999-0000', pix_name: 'Filial Dois', pix_city: 'Sao Jose' })]));
    expect(await accountsOf(id)).toEqual([
      { branch_id: null, pix_key: 'loja@exemplo.test', pix_name: 'FARMACIA SAO JOAO', pix_city: 'CURITIBA', removed: false },
      { branch_id: a.branch2.id, pix_key: '+5541999990000', pix_name: 'FILIAL DOIS', pix_city: 'SAO JOSE', removed: false },
    ]);
    const listed = (await list(a.admin)).find((f) => f.id === id).pix;
    expect(listed).toEqual([
      { branch_id: null, branch_name: null, pix_key: 'loja@exemplo.test', pix_name: 'FARMACIA SAO JOAO', pix_city: 'CURITIBA' },
      { branch_id: a.branch2.id, branch_name: a.branch2.name, pix_key: '+5541999990000', pix_name: 'FILIAL DOIS', pix_city: 'SAO JOSE' },
    ]);
    expect((await history(a.admin, id))[0].data.pix).toEqual(listed);

    // Cada tipo de chave, como o banco guarda.
    const document = cpf();
    for (const [typed, stored] of [
      [`${document.slice(0, 3)}.${document.slice(3, 6)}.${document.slice(6, 9)}-${document.slice(9)}`, document],
      ['123E4567-E12B-12D1-A456-426655440000', '123e4567-e12b-12d1-a456-426655440000'],
    ]) {
      const other = await save(a.admin, pix([account({ pix_key: typed })]));
      expect((await accountsOf(other))[0].pix_key, typed).toBe(stored);
    }

    // A lista substitui: conta que sai é tirada (exclusão lógica), a que muda é atualizada, sem chave sai.
    const name = (await row(id)).name;
    await save(a.admin, pix([account({ pix_city: 'Londrina' }), account({ branch_id: a.branch2.id, pix_key: ' ' })], { name }), id);
    const after = await accountsOf(id);
    expect(after.filter((x) => !x.removed)).toEqual([{ branch_id: null, pix_key: 'loja@exemplo.test', pix_name: 'FARMACIA SAO JOAO', pix_city: 'LONDRINA', removed: false }]);
    expect(after.filter((x) => x.removed).map((x) => x.branch_id)).toEqual([a.branch2.id]);
    // A filial pode voltar a ter conta.
    await save(a.admin, pix([account(), account({ branch_id: a.branch2.id })], { name }), id);
    expect((await accountsOf(id)).filter((x) => !x.removed)).toHaveLength(2);
    // Sem a lista, as contas saem; a forma pode deixar de ser PIX.
    await save(a.admin, { name, kind: 'pix' }, id);
    expect((await accountsOf(id)).filter((x) => !x.removed)).toEqual([]);
  });

  it('recusa conta inválida, filial repetida ou de outro grupo e conta fora do PIX', async () => {
    const document = cpf();
    const wrongCpf = `${document.slice(0, 10)}${(Number(document[10]) + 1) % 10}`;
    for (const accounts of [
      [account({ pix_key: 'sem-arroba' })], [account({ pix_key: '41999990000' })], [account({ pix_key: wrongCpf })],
      [account({ pix_name: '' })], [account({ pix_name: 'N'.repeat(26) })], [account({ pix_city: 'C'.repeat(16) })], [account({ pix_city: null })],
      [account(), account()], [account({ branch_id: a.branch1.id }), account({ branch_id: a.branch1.id })],
      [account({ branch_id: b.branch1.id })], [account({ branch_id: 'filial' })], ['texto'],
    ]) {
      await expect(save(a.admin, pix(accounts)), JSON.stringify(accounts)).rejects.toSatisfy(hasCode('FA017'));
    }
    await expect(save(a.admin, pix([account()], { kind: 'cash' }))).rejects.toSatisfy(hasCode('FA017'));
    await expect(save(a.admin, { ...pix(), pix: 'texto' })).rejects.toSatisfy(hasCode('FA017'));
    // Direto na tabela, as regras também valem.
    const id = await save(a.admin, pix());
    await expect(ownerPool.query("UPDATE payment_form SET kind = 'cash' WHERE id = $1", [id])).rejects.toSatisfy(hasCode('FA017'));
    await expect(ownerPool.query("UPDATE payment_form_pix SET pix_city = 'C' || repeat('x', 20) WHERE payment_form_id = $1", [id]))
      .rejects.toThrow(/payment_form_pix_data_check/);
    const cash = await save(a.admin, { name: `Dinheiro ${tag()}`, kind: 'cash' });
    await expect(ownerPool.query(
      "INSERT INTO payment_form_pix (economic_group_id, payment_form_id, pix_key, pix_name, pix_city) VALUES ($1, $2, 'k@x.test', 'A', 'B')",
      [a.group.id, cash],
    )).rejects.toSatisfy(hasCode('FA017'));
    await expect(asUser(a.admin, "UPDATE payment_form_pix SET pix_city = 'X' WHERE payment_form_id = $1 RETURNING id", [id])).rejects.toThrow();
    // Outro grupo não vê as contas.
    expect(await asUser(b.admin, 'SELECT id FROM v_payment_form_pix WHERE payment_form_id = $1', [id])).toEqual([]);
  });

  it('cada caixa recebe a conta da filial dele, ou a padrão; sem nenhuma, sem QR; mudança desce de novo', async () => {
    const id = await save(a.admin, pix([account(), account({ branch_id: a.branch2.id, pix_name: 'Filial Dois' })]));
    const first1 = await pull(a.terminal1);
    const first2 = await pull(a.terminal2);
    expect(formsIn(first1).get(id)).toMatchObject({ kind: 'pix', pix_key: 'loja@exemplo.test', pix_name: 'FARMACIA SAO JOAO', pix_city: 'CURITIBA' });
    expect(formsIn(first2).get(id)).toMatchObject({ pix_name: 'FILIAL DOIS' });

    // Só a conta da filial 2: a filial 1 fica sem QR (a mudança desce para os dois).
    const name = (await row(id)).name;
    await save(a.admin, pix([account({ branch_id: a.branch2.id, pix_name: 'Filial Dois' })], { name }), id);
    const step1 = formsIn(await pull(a.terminal1, first1.until));
    expect(step1.has(id)).toBe(true);
    expect(step1.get(id)).not.toHaveProperty('pix_key');
    expect(formsIn(await pull(a.terminal2, first2.until)).get(id)).toMatchObject({ pix_name: 'FILIAL DOIS' });

    const without = await save(a.admin, { name: `Pix sem QR ${tag()}`, kind: 'pix' });
    expect(formsIn(await pull(a.terminal1)).get(without)).not.toHaveProperty('pix_key');
  });

  // Foi o que falhou uma vez no CI: o cursor da descida para na transação aberta mais antiga do
  // servidor, mesmo uma que não mexe em forma de pagamento. A mudança atrasa uma descida; não se perde.
  it('transação aberta antes da mudança segura o cursor: a forma desce na descida seguinte', async () => {
    const id = await save(a.admin, pix());
    const first = await pull(a.terminal1);
    expect(formsIn(first).get(id)).toMatchObject({ pix_key: 'loja@exemplo.test' });

    const open = await ownerPool.connect();
    try {
      // Só pega um número de transação; não toca em nada.
      await open.query('BEGIN');
      const held = (await open.query('SELECT pg_current_xact_id()::text AS x')).rows[0].x;
      const name = (await row(id)).name;
      await save(a.admin, { name, kind: 'pix' }, id);

      // Sem esperar: a janela acaba na transação aberta e a mudança fica fora dela.
      const during = await pull(a.terminal1, first.until, false);
      expect(formsIn(during).has(id)).toBe(false);
      expect(BigInt(during.until)).toBeLessThanOrEqual(BigInt(held));
      expect(BigInt(during.until)).toBeGreaterThanOrEqual(BigInt(first.until));
      await open.query('COMMIT');

      // A descida seguinte parte de onde a anterior parou e traz a forma, já sem a conta.
      const after = formsIn(await pull(a.terminal1, during.until));
      expect(after.has(id)).toBe(true);
      expect(after.get(id)).toMatchObject({ kind: 'pix' });
      expect(after.get(id)).not.toHaveProperty('pix_key');
    } finally {
      await open.query('ROLLBACK');
      open.release();
    }
  });

  it('as colunas do Pix na própria forma saíram (a conta fica só por filial)', async () => {
    const columns = (await ownerPool.query(
      "SELECT column_name FROM information_schema.columns WHERE table_name = 'payment_form' AND column_name LIKE 'pix%'",
    )).rows;
    expect(columns).toEqual([]);
  });
});

describe('cupom de conferência automático', () => {
  it('desligado por padrão; liga e desliga na forma, com histórico e lista; desce para o caixa', async () => {
    const id = await save(a.admin, { name: `Conferência ${tag()}`, kind: 'credit_card', position: 23 });
    expect(await row(id)).toMatchObject({ auto_print_check_coupon: false });
    const first = await pull(a.terminal1);
    expect(formsIn(first).get(id)).toMatchObject({ auto_print_check_coupon: false });

    const name = (await row(id)).name;
    await save(a.admin, { name, kind: 'credit_card', position: 23, auto_print_check_coupon: true }, id);
    expect(await row(id)).toMatchObject({ auto_print_check_coupon: true });
    expect((await list(a.admin)).find((f) => f.id === id)).toMatchObject({ auto_print_check_coupon: true });
    expect((await history(a.admin, id))[0].data).toMatchObject({ auto_print_check_coupon: true });
    // A mudança desce de novo para o caixa.
    expect(formsIn(await pull(a.terminal1, first.until)).get(id)).toMatchObject({ auto_print_check_coupon: true });

    // Sem a opção no cadastro (como a tela manda tudo), volta ao padrão.
    await save(a.admin, { name, kind: 'credit_card', position: 23 }, id);
    expect(await row(id)).toMatchObject({ auto_print_check_coupon: false });
  });

  it('só aceita verdadeiro ou falso', async () => {
    for (const value of ['sim', 1, null]) {
      await expect(save(a.admin, { name: `INVÁLIDA ${tag()}`, kind: 'cash', auto_print_check_coupon: value }), String(value))
        .rejects.toSatisfy(hasCode('FA017'));
    }
  });
});

describe('forma no fechamento do caixa', () => {
  it('faz parte por padrão; desmarcada fica na lista, no histórico e desce para o caixa; o dinheiro faz parte sempre', async () => {
    const id = await save(a.admin, { name: `Fechamento ${tag()}`, kind: 'debit_card', position: 26 });
    expect(await row(id)).toMatchObject({ in_cash_closing: true });
    const { name } = await row(id);
    const first = await pull(a.terminal1);
    await save(a.admin, { name, kind: 'debit_card', position: 26, in_cash_closing: false }, id);
    expect((await list(a.admin)).find((f) => f.id === id)).toMatchObject({ in_cash_closing: false });
    expect((await history(a.admin, id))[0].data).toMatchObject({ in_cash_closing: false });
    expect(formsIn(await pull(a.terminal1, first.until)).get(id)).toMatchObject({ in_cash_closing: false });
    // Quem grava sem o campo não muda a opção.
    await save(a.admin, { name, kind: 'debit_card', position: 27 }, id);
    expect(await row(id)).toMatchObject({ in_cash_closing: false, position: 27 });

    const cash = await save(a.admin, { name: `Troco ${tag()}`, kind: 'cash', in_cash_closing: false });
    expect(await row(cash)).toMatchObject({ in_cash_closing: true });
    await expect(ownerPool.query('UPDATE payment_form SET in_cash_closing = false WHERE id = $1', [cash])).rejects.toThrow(/payment_form_cash_closing_check/);
    for (const value of ['sim', 1, null]) {
      await expect(save(a.admin, { name: `INVÁLIDA ${tag()}`, kind: 'pix', in_cash_closing: value }), String(value)).rejects.toSatisfy(hasCode('FA017'));
    }
  });
});

describe('impressão do cupom pela forma de pagamento', () => {
  it('automática por padrão; perguntar e não imprimir ficam na forma, no histórico, na lista e descem para o caixa', async () => {
    const id = await save(a.admin, { name: `Impressão ${tag()}`, kind: 'debit_card', position: 24 });
    expect(await row(id)).toMatchObject({ receipt_print: 'automatic' });
    const first = await pull(a.terminal1);
    expect(formsIn(first).get(id)).toMatchObject({ receipt_print: 'automatic' });

    const name = (await row(id)).name;
    let until = first.until;
    for (const mode of ['ask', 'none', 'automatic']) {
      await save(a.admin, { name, kind: 'debit_card', position: 24, receipt_print: mode }, id);
      expect(await row(id)).toMatchObject({ receipt_print: mode });
      expect((await list(a.admin)).find((f) => f.id === id)).toMatchObject({ receipt_print: mode });
      expect((await history(a.admin, id))[0].data).toMatchObject({ receipt_print: mode });
      const next = await pull(a.terminal1, until);
      expect(formsIn(next).get(id)).toMatchObject({ receipt_print: mode });
      until = next.until;
    }

    // Quem grava sem o campo não muda a opção.
    await save(a.admin, { name, kind: 'debit_card', position: 24, receipt_print: 'none' }, id);
    await save(a.admin, { name, kind: 'debit_card', position: 25 }, id);
    expect(await row(id)).toMatchObject({ receipt_print: 'none', position: 25 });
  });

  it('só aceita as três opções', async () => {
    for (const value of ['sempre', 'AUTOMATIC', '', 1, true, null]) {
      await expect(save(a.admin, { name: `INVÁLIDA ${tag()}`, kind: 'cash', receipt_print: value }), String(value))
        .rejects.toSatisfy(hasCode('FA017'));
    }
    await expect(ownerPool.query(`UPDATE payment_form SET receipt_print = 'talvez'`)).rejects.toThrow(/payment_form_receipt_print_check/);
  });
});
