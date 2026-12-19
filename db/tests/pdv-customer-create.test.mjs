import { randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal } from './helpers.mjs';

// Cadastro de cliente na tela de vendas do PDV (com internet).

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
  asTerminal(terminal, 'SELECT app.pdv_create_customer($1, $2::jsonb) AS r', [operator?.id ?? null, JSON.stringify(data)])
    .then((r) => r[0].r);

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

describe('cliente cadastrado no caixa', () => {
  it('o operador que vende na filial cadastra; o cliente já fica guardado no terminal, com os consentimentos marcados', async () => {
    const document = cpf();
    const result = await create(a.terminal1, cashier, {
      name: '  Maria  Fictícia ', document: `${document.slice(0, 3)}.${document.slice(3, 6)}.${document.slice(6, 9)}-${document.slice(9)}`,
      phone: '(11) 98888-7777', birthDate: '1990-05-20', consents: { cashback: true, marketing: false },
    });
    expect(result.data).toMatchObject({ name: 'MARIA  FICTÍCIA', document });
    const row = (await ownerPool.query('SELECT * FROM customer WHERE id = $1', [result.id])).rows[0];
    expect(row).toMatchObject({ economic_group_id: a.group.id, person_type: 'individual', document, phone: '11988887777' });
    expect((await ownerPool.query('SELECT purpose, granted, channel FROM customer_consent_event WHERE customer_id = $1', [result.id])).rows)
      .toEqual([{ purpose: 'cashback', granted: true, channel: 'store' }]);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM pdv_customer_cache WHERE customer_id = $1 AND terminal_id = $2', [result.id, a.terminal1.id])).rows[0].n)
      .toBe(1);

    // CPF repetido no grupo: FA901. Em outro grupo, pode.
    await expect(create(a.terminal2, a.admin, { name: 'Outra Pessoa', document })).rejects.toSatisfy(hasCode('FA901'));
    await expect(create(b.terminal1, b.admin, { name: 'Outra Pessoa', document })).resolves.toMatchObject({ id: expect.any(String) });
  });

  it('recusa operador sem permissão na filial, de outro grupo ou ausente; e dados inválidos', async () => {
    // O operador vende só na filial 1: no terminal da filial 2, não.
    await expect(create(a.terminal2, cashier, { name: 'Cliente Sem Permissão', document: cpf() })).rejects.toSatisfy(hasCode('FA002'));
    await expect(create(a.terminal1, b.admin, { name: 'Cliente Outro Grupo', document: cpf() })).rejects.toSatisfy(hasCode('FA002'));
    await expect(create(a.terminal1, null, { name: 'Cliente Sem Operador', document: cpf() })).rejects.toSatisfy(hasCode('FA002'));
    await ownerPool.query('UPDATE user_account SET is_active = false WHERE id = $1', [a.secondAdmin.id]);
    await expect(create(a.terminal1, a.secondAdmin, { name: 'Cliente Inativo', document: cpf() })).rejects.toSatisfy(hasCode('FA002'));

    await expect(create(a.terminal1, cashier, { name: 'Jo', document: cpf() })).rejects.toSatisfy(hasCode('FA904'));
    await expect(create(a.terminal1, cashier, { name: '   ', document: cpf() })).rejects.toSatisfy(hasCode('FA904'));
    await expect(create(a.terminal1, cashier, { name: 'Cliente CPF Errado', document: '12345678900' })).rejects.toSatisfy(hasCode('FA902'));
    await expect(create(a.terminal1, cashier, { name: 'Cliente Sem CPF' })).rejects.toSatisfy(hasCode('FA902'));
    await expect(create(a.terminal1, cashier, { name: 'Cliente Fone Curto', document: cpf(), phone: '1234' })).rejects.toSatisfy(hasCode('FA904'));
    await expect(create(a.terminal1, cashier, { name: 'Cliente Nascido Antes', document: cpf(), birthDate: '1800-01-01' })).rejects.toSatisfy(hasCode('FA904'));
    await expect(asTerminal(a.terminal1, 'SELECT app.pdv_create_customer($1, $2::jsonb)', [cashier.id, '[]'])).rejects.toSatisfy(hasCode('FA904'));
  });

  it('sem terminal, não cadastra', async () => {
    const client = await appPool.connect();
    try {
      await client.query('BEGIN');
      await expect(client.query('SELECT app.pdv_create_customer($1, $2::jsonb)', [cashier.id, JSON.stringify({ name: 'Cliente Teste', document: cpf() })]))
        .rejects.toSatisfy(hasCode('FA306'));
    } finally {
      await client.query('ROLLBACK');
      client.release();
    }
  });
});

describe('compra por e-mail no cadastro do caixa', () => {
  const dataOf = async (terminal, id) =>
    (await ownerPool.query('SELECT d.data FROM app.pdv_customer_data($1, ARRAY[$2::uuid]) d', [terminal.id, id])).rows[0].data;
  const xidOf = async (id) =>
    (await ownerPool.query("SELECT xid::text AS x FROM sync_change WHERE entity = 'customer' AND entity_id = $1 AND deleted_at IS NULL", [id])).rows[0]?.x ?? null;

  it('pede o e-mail; registra o consentimento; o caixa recebe só o endereço mascarado, quando a filial envia', async () => {
    await expect(create(a.terminal1, cashier, { name: 'Sem Email', document: cpf(), consents: { purchase_email: true } }))
      .rejects.toSatisfy(hasCode('FA655'));
    const result = await create(a.terminal1, cashier, {
      name: 'Joana Fictícia', document: cpf(), email: ' Joana.Ficticia@Exemplo.test ', consents: { purchase_email: true },
    });
    expect((await ownerPool.query('SELECT purpose, granted, channel FROM customer_consent_event WHERE customer_id = $1', [result.id])).rows)
      .toEqual([{ purpose: 'purchase_email', granted: true, channel: 'store' }]);
    // A filial ainda não envia: nada de aviso.
    expect(result.data.purchase_email_to).toBeNull();
    // Mensagens pelo WhatsApp: o cadastro rápido registra a autorização.
    const zap = await create(a.terminal1, cashier, { name: 'Zeca Fictício', document: cpf(), phone: '41999990000', consents: { whatsapp: true } });
    expect((await ownerPool.query('SELECT purpose, granted, channel FROM customer_consent_event WHERE customer_id = $1', [zap.id])).rows)
      .toEqual([{ purpose: 'whatsapp', granted: true, channel: 'store' }]);

    // A filial liga o envio: o cliente guardado no caixa desce de novo, agora com o endereço mascarado.
    const before = await xidOf(result.id);
    const { rows: [account] } = await ownerPool.query(
      `INSERT INTO branch_mail_account (economic_group_id, branch_id, address, smtp_host, smtp_port, imap_host, imap_port,
                                        encrypted_password, password_set_at, send_purchases)
       VALUES ($1, $2, 'loja@farmacia.test', 'smtp.farmacia.test', 587, 'imap.farmacia.test', 993, $3, now(), true) RETURNING id`,
      [a.group.id, a.branch1.id, Buffer.alloc(40, 2)],
    );
    expect(await xidOf(result.id)).not.toBe(before);
    expect((await dataOf(a.terminal1, result.id)).purchase_email_to).toBe('j***@exemplo.test');
    // Outro terminal de outra filial, sem o envio: nada.
    await ownerPool.query('INSERT INTO pdv_customer_cache (economic_group_id, terminal_id, customer_id) VALUES ($1, $2, $3)', [a.group.id, a.terminal2.id, result.id]);
    expect((await dataOf(a.terminal2, result.id)).purchase_email_to).toBeNull();

    // Desligar o envio também desce de novo; outra mudança da conta não.
    const on = await xidOf(result.id);
    await ownerPool.query("UPDATE branch_mail_account SET smtp_host = 'smtp2.farmacia.test' WHERE id = $1", [account.id]);
    expect(await xidOf(result.id)).toBe(on);
    await ownerPool.query('UPDATE branch_mail_account SET send_purchases = false WHERE id = $1', [account.id]);
    expect(await xidOf(result.id)).not.toBe(on);
    expect((await dataOf(a.terminal1, result.id)).purchase_email_to).toBeNull();
    await ownerPool.query('UPDATE branch_mail_account SET send_purchases = true WHERE id = $1', [account.id]);

    // O cliente revoga: desce de novo, sem o aviso. Outro consentimento também desce? Só o de e-mail conta aqui.
    const granted = await xidOf(result.id);
    await ownerPool.query(
      "INSERT INTO customer_consent_event (economic_group_id, customer_id, purpose, granted, channel) VALUES ($1, $2, 'purchase_email', false, 'phone')",
      [a.group.id, result.id],
    );
    expect(await xidOf(result.id)).not.toBe(granted);
    expect((await dataOf(a.terminal1, result.id)).purchase_email_to).toBeNull();
    const revoked = await xidOf(result.id);
    await ownerPool.query(
      "INSERT INTO customer_consent_event (economic_group_id, customer_id, purpose, granted, channel) VALUES ($1, $2, 'marketing', true, 'store')",
      [a.group.id, result.id],
    );
    expect(await xidOf(result.id)).toBe(revoked);
    // A conta apagada desce de novo também.
    await ownerPool.query('UPDATE branch_mail_account SET deleted_at = now() WHERE id = $1', [account.id]);
    expect(await xidOf(result.id)).not.toBe(revoked);
  });
});
