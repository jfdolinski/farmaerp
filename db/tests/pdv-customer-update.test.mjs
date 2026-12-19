import { randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal } from './helpers.mjs';

// Correção do cadastro do cliente na tela de vendas do PDV (com internet).

let a;
let b;
let cashier;

/** CPF com dígitos certos, gerado ao acaso (não é de ninguém de propósito). */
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

async function asTerminal(terminal, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setTerminal(client, terminal.id);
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
const create = (terminal, operator, data) =>
  asTerminal(terminal, 'SELECT app.pdv_create_customer($1, $2::jsonb) AS r', [operator.id, JSON.stringify(data)]).then((r) => r[0].r);
const update = (terminal, operator, id, data) =>
  asTerminal(terminal, 'SELECT app.pdv_update_customer($1, $2, $3::jsonb) AS r', [operator?.id ?? null, id, JSON.stringify(data)])
    .then((r) => r[0].r);
const consents = (terminal, operator, id) =>
  asTerminal(terminal, 'SELECT app.pdv_customer_consents($1, $2) AS r', [operator?.id ?? null, id]).then((r) => r[0].r);
const events = async (id) =>
  (await ownerPool.query('SELECT purpose, granted FROM customer_consent_event WHERE customer_id = $1 ORDER BY created_at, id', [id])).rows;

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const { rows: [user] } = await ownerPool.query(
    'INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Operador ${randomInt(1e6)}`],
  );
  const { rows: [role] } = await ownerPool.query("SELECT * FROM role WHERE economic_group_id = $1 AND name = 'OPERADOR DE CAIXA'", [a.group.id]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, a.branch1.id]);
  cashier = user;
});
afterAll(closePools);

describe('cadastro do cliente corrigido no caixa', () => {
  it('corrige nome, CPF, nascimento e e-mail; fica no nome do operador; endereço e telefone não mudam', async () => {
    const created = await create(a.terminal1, cashier, {
      name: 'Mara Ficticia', document: cpf(), phone: '11988887777', birthDate: '1990-05-20',
      postalCode: '01001000', street: 'Rua de Teste', streetNumber: '10', district: 'Centro', city: 'São Paulo', cityCode: '3550308', state: 'SP',
    });
    const document = cpf();
    const result = await update(a.terminal1, cashier, created.id, {
      name: '  Maria Fictícia ', document, birthDate: '1991-06-21', email: ' Maria@Exemplo.test ',
    });
    expect(result.data).toMatchObject({ name: 'MARIA FICTÍCIA', document, birth_date: '1991-06-21', email: 'maria@exemplo.test', phone: '11988887777' });
    expect(result.data.addresses).toHaveLength(1);
    expect(result.consents).toEqual({ cashback: false, marketing: false, purchase_email: false, whatsapp: false });
    const row = (await ownerPool.query('SELECT updated_by, version, street FROM customer WHERE id = $1', [created.id])).rows[0];
    expect(row).toMatchObject({ updated_by: cashier.id, street: 'RUA DE TESTE' });
    expect(Number(row.version)).toBeGreaterThan(1);

    // Outro terminal da rede corrige e passa a acompanhar o cliente.
    await update(a.terminal2, a.admin, created.id, { name: 'Maria Fictícia', document, email: 'maria@exemplo.test' });
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM pdv_customer_cache WHERE customer_id = $1 AND terminal_id = $2', [created.id, a.terminal2.id])).rows[0].n)
      .toBe(1);
    // Nascimento que não veio é apagado: a tela manda o cadastro inteiro.
    expect((await ownerPool.query('SELECT birth_date FROM customer WHERE id = $1', [created.id])).rows[0].birth_date).toBeNull();
  });

  it('documento de outro cliente, CPF errado e nome curto são recusados, e nada muda', async () => {
    const other = await create(a.terminal1, cashier, { name: 'Outro Cliente', document: cpf() });
    const mine = await create(a.terminal1, cashier, { name: 'Cliente Meu', document: cpf() });
    const taken = (await ownerPool.query('SELECT document FROM customer WHERE id = $1', [other.id])).rows[0].document;
    await expect(update(a.terminal1, cashier, mine.id, { name: 'CLIENTE MEU', document: taken })).rejects.toSatisfy(hasCode('FA901'));
    await expect(update(a.terminal1, cashier, mine.id, { name: 'CLIENTE MEU', document: '12345678900' })).rejects.toSatisfy(hasCode('FA902'));
    await expect(update(a.terminal1, cashier, mine.id, { name: 'JO', document: mine.data.document })).rejects.toSatisfy(hasCode('FA904'));
    await expect(update(a.terminal1, cashier, mine.id, { name: 'CLIENTE MEU', document: mine.data.document, birthDate: '1800-01-01' }))
      .rejects.toSatisfy(hasCode('FA904'));
    await expect(asTerminal(a.terminal1, 'SELECT app.pdv_update_customer($1, $2, $3::jsonb)', [cashier.id, mine.id, '[]'])).rejects.toSatisfy(hasCode('FA904'));
    expect((await ownerPool.query('SELECT name, document, version FROM customer WHERE id = $1', [mine.id])).rows[0])
      .toMatchObject({ name: 'CLIENTE MEU', document: mine.data.document, version: '1' });
  });

  it('só quem pode cadastrar na filial corrige; cliente de outro grupo não existe', async () => {
    const mine = await create(a.terminal1, cashier, { name: 'Cliente Protegido', document: cpf() });
    const data = { name: 'Cliente Alterado', document: mine.data.document };
    // O operador vende só na filial 1: no terminal da filial 2, não.
    await expect(update(a.terminal2, cashier, mine.id, data)).rejects.toSatisfy(hasCode('FA002'));
    await expect(update(a.terminal1, b.admin, mine.id, data)).rejects.toSatisfy(hasCode('FA002'));
    await expect(update(a.terminal1, null, mine.id, data)).rejects.toSatisfy(hasCode('FA002'));
    await expect(consents(a.terminal2, cashier, mine.id)).rejects.toSatisfy(hasCode('FA002'));
    await expect(update(b.terminal1, b.admin, mine.id, data)).rejects.toSatisfy(hasCode('FA006'));
    await expect(consents(b.terminal1, b.admin, mine.id)).rejects.toSatisfy(hasCode('FA006'));
    expect((await ownerPool.query('SELECT name FROM customer WHERE id = $1', [mine.id])).rows[0].name).toBe('CLIENTE PROTEGIDO');

    const client = await appPool.connect();
    try {
      await client.query('BEGIN');
      await expect(client.query('SELECT app.pdv_update_customer($1, $2, $3::jsonb)', [cashier.id, mine.id, JSON.stringify(data)]))
        .rejects.toSatisfy(hasCode('FA306'));
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });

  it('consentimentos: só a decisão que mudou vira evento; compra por e-mail exige o e-mail', async () => {
    const mine = await create(a.terminal1, cashier, { name: 'Cliente Consente', document: cpf(), consents: { cashback: true } });
    const base = { name: 'Cliente Consente', document: mine.data.document };
    expect(await consents(a.terminal1, cashier, mine.id)).toEqual({ cashback: true, marketing: false, purchase_email: false, whatsapp: false });

    await expect(update(a.terminal1, cashier, mine.id, { ...base, consents: { purchase_email: true } })).rejects.toSatisfy(hasCode('FA655'));
    const result = await update(a.terminal1, cashier, mine.id, {
      ...base, email: 'cliente@exemplo.test', consents: { cashback: true, marketing: true, purchase_email: true },
    });
    expect(result.consents).toEqual({ cashback: true, marketing: true, purchase_email: true, whatsapp: false });
    expect(await events(mine.id)).toEqual([
      { purpose: 'cashback', granted: true }, { purpose: 'marketing', granted: true }, { purpose: 'purchase_email', granted: true },
    ]);

    // Tirar o e-mail de quem recebe as compras por e-mail: recusado, a não ser que desmarque junto.
    await expect(update(a.terminal1, cashier, mine.id, base)).rejects.toSatisfy(hasCode('FA655'));
    const cleared = await update(a.terminal1, cashier, mine.id, { ...base, consents: { cashback: false, purchase_email: false } });
    expect(cleared.consents).toEqual({ cashback: false, marketing: true, purchase_email: false, whatsapp: false });
    expect(cleared.data.email).toBeNull();
    expect(await events(mine.id)).toHaveLength(5);
    // Mensagens pelo WhatsApp: marca e desmarca como as outras finalidades.
    expect((await update(a.terminal1, cashier, mine.id, { ...base, consents: { whatsapp: true } })).consents.whatsapp).toBe(true);
    expect((await update(a.terminal1, cashier, mine.id, { ...base, consents: { whatsapp: true } })).consents.whatsapp).toBe(true);
    expect((await update(a.terminal1, cashier, mine.id, { ...base, consents: { whatsapp: false } })).consents.whatsapp).toBe(false);
    expect((await events(mine.id)).slice(5)).toEqual([{ purpose: 'whatsapp', granted: true }, { purpose: 'whatsapp', granted: false }]);
  });

  it('pessoa jurídica: razão social, fantasia e inscrição estadual; o tipo de pessoa não muda', async () => {
    const { rows: [company] } = await ownerPool.query(
      `INSERT INTO customer (economic_group_id, person_type, document, name, city_code, state)
       VALUES ($1, 'company', '11222333000181', 'Empresa de Teste Ltda', '3550308', 'SP') RETURNING id`, [a.group.id],
    );
    const result = await update(a.terminal1, cashier, company.id, {
      name: 'Empresa Corrigida Ltda', document: '11.222.333/0001-81', tradeName: 'Loja de Teste', stateRegistration: 'ISENTO', birthDate: '1990-01-01',
    });
    expect(result.data).toMatchObject({ person_type: 'company', name: 'EMPRESA CORRIGIDA LTDA', trade_name: 'LOJA DE TESTE', birth_date: null });
    await expect(update(a.terminal1, cashier, company.id, { name: 'EMPRESA CORRIGIDA LTDA', document: cpf() })).rejects.toSatisfy(hasCode('FA902'));
  });
});
