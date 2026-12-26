import { randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// 0347: forma de pagamento padrão do cliente (o crediário preenche a vazia) e redes sociais.
let a;
let b;
let forms;

function cpf() {
  const digits = Array.from({ length: 9 }, () => randomInt(10));
  if (new Set(digits).size === 1) digits[0] = (digits[0] + 1) % 10;
  for (const size of [9, 10]) {
    const sum = digits.slice(0, size).reduce((total, digit, index) => total + digit * (size + 1 - index), 0);
    const rest = (sum * 10) % 11;
    digits.push(rest === 10 ? 0 : rest);
  }
  return digits.join('');
}
async function run(setup, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
    const { rows } = await client.query(sql, params);
    await client.query('COMMIT');
    return rows;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const asUser = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);
const asTerminal = (sql, params) => run((c) => setTerminal(c, a.terminal1.id), sql, params);
const newCustomer = async () => {
  const document = cpf();
  const [{ id }] = await asUser(a.admin, 'SELECT app.create_customer($1::jsonb) AS id', [JSON.stringify({ personType: 'individual', name: 'Cliente Padrão', document })]);
  return { id, document };
};
const update = (customer, data) =>
  asUser(a.admin, 'SELECT app.update_customer($1, $2::jsonb)', [customer.id, JSON.stringify({ name: 'Cliente Padrão', document: customer.document, ...data })]);
const defaultOf = async ({ id }) => (await ownerPool.query('SELECT default_payment_form_id AS f FROM customer WHERE id = $1', [id])).rows[0].f;
const openCredit = ({ id }) => asUser(a.admin, 'SELECT app.open_credit_account($1, $2, 100, NULL)', [id, a.branch1.id]);
const saveSocial = (customer, data, id = null, user = a.admin) =>
  asUser(user, 'SELECT app.save_customer_social($1, $2, $3::jsonb) AS id', [customer.id, id, JSON.stringify(data)]).then((r) => r[0].id);
const socials = async ({ id }) => (await asUser(a.admin, 'SELECT app.customer_contacts($1) AS c', [id]))[0].c.socials;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const { rows } = await ownerPool.query('SELECT economic_group_id AS g, kind, id FROM payment_form WHERE economic_group_id = ANY ($1)', [[a.group.id, b.group.id]]);
  forms = (group, kind) => rows.find((r) => r.g === group.id && r.kind === kind).id;
});
afterAll(closePools);

describe('forma de pagamento padrão', () => {
  it('abrir o crediário preenche a vazia e mantém a escolhida', async () => {
    const empty = await newCustomer();
    expect(await defaultOf(empty)).toBeNull();
    await openCredit(empty);
    expect(await defaultOf(empty)).toBe(forms(a.group, 'store_credit'));

    const chosen = await newCustomer();
    await update(chosen, { defaultPaymentFormId: forms(a.group, 'pix') });
    await openCredit(chosen);
    expect(await defaultOf(chosen)).toBe(forms(a.group, 'pix'));
  });

  it('só muda quando vem no pedido; vazio tira; forma de outro grupo não entra', async () => {
    const customer = await newCustomer();
    await update(customer, { defaultPaymentFormId: forms(a.group, 'pix') });
    await update(customer, {});
    expect(await defaultOf(customer)).toBe(forms(a.group, 'pix'));
    await expect(update(customer, { defaultPaymentFormId: forms(b.group, 'pix') })).rejects.toSatisfy(hasCode('FA006'));
    await update(customer, { defaultPaymentFormId: '' });
    expect(await defaultOf(customer)).toBeNull();
  });

  it('sem forma de crediário ativa, o crediário abre e o campo fica vazio', async () => {
    const form = forms(a.group, 'store_credit');
    await ownerPool.query('UPDATE payment_form SET active = false WHERE id = $1', [form]);
    try {
      const customer = await newCustomer();
      await openCredit(customer);
      expect(await defaultOf(customer)).toBeNull();
    } finally {
      await ownerPool.query('UPDATE payment_form SET active = true WHERE id = $1', [form]);
    }
  });

  it('o PDV muda a forma, e o desatualizado (sem o campo) não apaga', async () => {
    const customer = await newCustomer();
    const edit = async (data) =>
      (await asTerminal('SELECT app.pdv_update_customer($1, $2, $3::jsonb) AS r', [a.admin.id, customer.id, JSON.stringify({ name: 'Cliente Padrão', document: customer.document, ...data })]))[0].r.data;
    expect((await edit({ defaultPaymentFormId: forms(a.group, 'pix') })).default_payment_form_id).toBe(forms(a.group, 'pix'));
    expect((await edit({})).default_payment_form_id).toBe(forms(a.group, 'pix'));
    expect((await edit({ defaultPaymentFormId: null })).default_payment_form_id).toBeNull();
  });
});

describe('redes sociais', () => {
  it('inclui várias, altera, recusa repetida e tira', async () => {
    const customer = await newCustomer();
    const insta = await saveSocial(customer, { network: 'instagram', handle: ' @Maria.Silva ' });
    await saveSocial(customer, { network: 'telegram', handle: '41999990000' });
    expect(await socials(customer)).toEqual([
      { id: insta, network: 'instagram', handle: '@Maria.Silva' },
      expect.objectContaining({ network: 'telegram', handle: '41999990000' }),
    ]);
    for (const bad of [{ network: 'orkut', handle: 'x' }, { network: 'instagram', handle: 'a'.repeat(101) }]) {
      await expect(saveSocial(customer, bad)).rejects.toSatisfy(hasCode('FA436'));
    }
    for (const bad of [{ network: 'instagram', handle: '  ' }, { handle: 'x' }]) await expect(saveSocial(customer, bad)).rejects.toSatisfy(hasCode('FA436'));
    await expect(saveSocial(customer, { network: 'instagram', handle: '@maria.silva' })).rejects.toSatisfy(hasCode('FA436'));
    await saveSocial(customer, { network: 'instagram', handle: '@maria' }, insta);
    await asUser(a.admin, "SELECT app.remove_customer_contact('social', $1)", [insta]);
    expect((await socials(customer)).map((s) => s.network)).toEqual(['telegram']);
    await expect(asUser(b.admin, "SELECT app.remove_customer_contact('social', $1)", [insta])).rejects.toSatisfy(hasCode('FA006'));
    await expect(saveSocial(customer, { network: 'other', handle: 'x' }, null, b.admin)).rejects.toSatisfy(hasCode('FA006'));
  });

  it('o PDV grava e recebe na descida do cliente', async () => {
    const customer = await newCustomer();
    const [{ r }] = await asTerminal("SELECT app.pdv_save_customer_contact($1, $2, 'social', NULL, $3::jsonb) AS r", [
      a.admin.id, customer.id, JSON.stringify({ network: 'tiktok', handle: 'maria' })]);
    expect(r.socials).toEqual([expect.objectContaining({ network: 'tiktok', handle: 'maria' })]);
  });
});
