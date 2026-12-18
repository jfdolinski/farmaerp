import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { asOwner, asUser, branchCnpj, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Status próprio da rede (0276): a filial sem status próprio segue a rede; a com status próprio é
// exceção. product_branch_status.status continua sendo o status em vigor de cada filial.

let a;

function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = base.split('').reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}

const create = async (client) =>
  (await client.query('SELECT app.create_product($1::jsonb) AS id', [
    JSON.stringify({ displayName: 'Produto Rede', barcode: gtin() }),
  ])).rows[0].id;
const setStatus = (client, product, network, branches, status, reason = 'Motivo do teste') =>
  client.query('SELECT app.set_product_status($1, $2, $3, $4, $5)', [
    product, network, branches.map((x) => x.id), status, reason,
  ]);
const reactivate = (client, product, network, branches, status = 'active', reason = 'Voltou a vender') =>
  client.query('SELECT app.reactivate_product($1, $2, $3, $4, $5)', [
    product, network, branches.map((x) => x.id), status, reason,
  ]);
const networkOf = async (client, product) =>
  (await client.query('SELECT status FROM v_product_network_status WHERE product_id = $1', [product])).rows[0]?.status;
const rowOf = async (client, product, branch) =>
  (await client.query('SELECT * FROM app.product_branch_grid($1)', [product])).rows.find(
    (row) => row.branch_id === branch.id,
  );
const events = async (client, product) =>
  (await client.query(
    `SELECT e.branch_id, e.old_status, e.new_status, e.follows_network, e.reason
       FROM v_product_status_event e
       LEFT JOIN v_product_branch_status s ON s.id = e.product_branch_status_id
       LEFT JOIN v_product_network_status n ON n.id = e.product_network_status_id
      WHERE COALESCE(s.product_id, n.product_id) = $1
      ORDER BY e.created_at, e.id`,
    [product],
  )).rows;

/** Confere o código do erro e segue na mesma transação (o savepoint desfaz só a tentativa). */
async function fails(client, run, code) {
  await client.query('SAVEPOINT attempt');
  await expect(run()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO SAVEPOINT attempt');
}

/** Usuário com as permissões informadas, num perfil restrito a uma filial (ou em todas). */
async function userWith(client, codes, { branches = [], scope = null } = {}) {
  const { rows: [user] } = await client.query(
    'INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *',
    [a.group.id, `Usuário ${randomBytes(3).toString('hex')}`],
  );
  const { rows: [role] } = await client.query(
    'INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING *',
    [a.group.id, `Perfil ${randomBytes(4).toString('hex')}`],
  );
  await client.query(
    'INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = ANY ($2)',
    [role.id, codes],
  );
  for (const branch of branches) {
    await client.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
  }
  await client.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, scope?.id ?? null]);
  return user;
}

/** Dentro de uma transação desfeita no fim, com savepoint para conferir erros e seguir. */
async function inOwnerTransaction(fn) {
  const client = await ownerPool.connect();
  try {
    await client.query('BEGIN');
    await setUser(client, a.admin.id);
    await fn(client);
  } finally {
    await client.query('ROLLBACK');
    client.release();
  }
}

beforeAll(async () => {
  ({ a } = await createFixtures());
});
afterAll(closePools);

describe('status da rede', () => {
  it('produto novo nasce com a rede ativa e todas as filiais seguindo a rede', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      expect(await networkOf(client, id)).toBe('active');
      for (const branch of [a.branch1, a.branch2, a.branchFree]) {
        expect(await rowOf(client, id, branch)).toMatchObject({ status: 'active', follows_network: true });
      }
    });
  });

  it('mudar a rede muda as filiais que seguem a rede, não as que têm status próprio', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      await setStatus(client, id, false, [a.branch1], 'on_order', 'Só por encomenda aqui');
      await setStatus(client, id, true, [], 'blocked', '  Falta no distribuidor ');
      expect(await networkOf(client, id)).toBe('blocked');
      expect(await rowOf(client, id, a.branch1)).toMatchObject({ status: 'on_order', follows_network: false });
      expect(await rowOf(client, id, a.branch2)).toMatchObject({ status: 'blocked', follows_network: true });
      expect(await rowOf(client, id, a.branchFree)).toMatchObject({ status: 'blocked', follows_network: true });
      const history = await events(client, id);
      expect(history).toHaveLength(2);
      expect(history[1]).toEqual({
        branch_id: null, old_status: 'active', new_status: 'blocked', follows_network: false,
        reason: 'Falta no distribuidor',
      });
    });
  });

  it('a mudança da rede grava nas linhas das filiais que seguem a rede (a descida ao PDV vem junto)', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      await setStatus(client, id, false, [a.branch1], 'on_order');
      const versions = async () =>
        Object.fromEntries((await client.query(
          'SELECT branch_id, version FROM v_product_branch_status WHERE product_id = $1', [id],
        )).rows.map((row) => [row.branch_id, Number(row.version)]));
      const before = await versions();
      await setStatus(client, id, true, [], 'blocked');
      const after = await versions();
      expect(after[a.branch1.id]).toBe(before[a.branch1.id]);
      expect(after[a.branch2.id]).toBe(before[a.branch2.id] + 1);
      expect(after[a.branchFree.id]).toBe(before[a.branchFree.id] + 1);
    });
  });

  it('a mesma mudança na rede não gera registro', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      await setStatus(client, id, true, [], 'active');
      expect(await events(client, id)).toEqual([]);
    });
  });

  it('a rede não fica sem status: seguir a rede só vale para filial', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      await fails(client, () => setStatus(client, id, true, [], null), 'FA005');
    });
  });

  it('exige a rede ou ao menos uma filial, e motivo', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      await fails(client, () => setStatus(client, id, false, [], 'blocked'), 'FA005');
      await fails(client, () => setStatus(client, id, true, [], 'blocked', ' '), 'FA302');
    });
  });

  it('rede e filiais na mesma ação: tudo ou nada', async () => {
    await inOwnerTransaction(async (client) => {
      const id = await create(client);
      const limited = await userWith(client, ['products.status', 'products.view'], { branches: [a.branch1], scope: a.branch1 });
      await setUser(client, limited.id);
      // O perfil de uma filial não muda a rede.
      await fails(client, () => setStatus(client, id, true, [a.branch1], 'blocked'), 'FA002');
      await setUser(client, a.admin.id);
      expect(await networkOf(client, id)).toBe('active');
      expect((await rowOf(client, id, a.branch1)).status).toBe('active');
      // Marcar a rede e uma filial que segue a rede: a filial muda junto e continua seguindo.
      await setStatus(client, id, true, [a.branch1], 'on_order');
      expect(await networkOf(client, id)).toBe('on_order');
      expect(await rowOf(client, id, a.branch1)).toMatchObject({ status: 'on_order', follows_network: true });
    });
  });

  it('filial nova nasce com o status da rede de cada produto', async () => {
    await asOwner(async (client) => {
      await setUser(client, a.admin.id);
      const id = await create(client);
      await setStatus(client, id, true, [], 'blocked');
      const { rows: [branch] } = await client.query(
        `INSERT INTO branch (company_id, name, cnpj) VALUES ($1, 'Nova da rede', $2) RETURNING id`,
        [a.company.id, branchCnpj(a.root, 88)],
      );
      const { rows } = await client.query(
        'SELECT status, follows_network FROM product_branch_status WHERE product_id = $1 AND branch_id = $2',
        [id, branch.id],
      );
      expect(rows).toEqual([{ status: 'blocked', follows_network: true }]);
    });
  });
});

describe('status próprio da filial', () => {
  it('o mesmo status numa filial que segue a rede vira status próprio, com registro', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      await setStatus(client, id, false, [a.branch1], 'active', 'Fica ativo aqui');
      expect(await rowOf(client, id, a.branch1)).toMatchObject({ status: 'active', follows_network: false });
      await setStatus(client, id, true, [], 'blocked');
      expect((await rowOf(client, id, a.branch1)).status).toBe('active');
      // De novo o mesmo status, já próprio: nada a registrar.
      await setStatus(client, id, false, [a.branch1], 'active');
      expect((await events(client, id)).filter((row) => row.branch_id === a.branch1.id)).toHaveLength(1);
    });
  });

  it('voltar a seguir a rede pega o status da rede e fica no histórico', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      await setStatus(client, id, false, [a.branch1], 'on_order');
      await setStatus(client, id, true, [], 'blocked');
      await setStatus(client, id, false, [a.branch1], null, 'Volta ao padrão');
      expect(await rowOf(client, id, a.branch1)).toMatchObject({ status: 'blocked', follows_network: true });
      const last = (await events(client, id)).at(-1);
      expect(last).toEqual({
        branch_id: a.branch1.id, old_status: 'on_order', new_status: 'blocked', follows_network: true,
        reason: 'Volta ao padrão',
      });
      // Já segue a rede: nada a registrar.
      await setStatus(client, id, false, [a.branch1], null);
      expect(await events(client, id)).toHaveLength(3);
    });
  });
});

describe('inativo na rede', () => {
  it('rede inativa não volta pela ação comum, só pela reativação', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      await setStatus(client, id, true, [], 'inactive');
      expect((await rowOf(client, id, a.branch2)).status).toBe('inactive');
      await fails(client, () => setStatus(client, id, true, [], 'active'), 'FA359');
    });
  });

  it('a reativação da rede reativa as filiais que seguem a rede', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      await setStatus(client, id, false, [a.branch1], 'inactive');
      await setStatus(client, id, true, [], 'inactive');
      await reactivate(client, id, true, [], 'on_order', 'Voltou ao mix');
      expect(await networkOf(client, id)).toBe('on_order');
      expect((await rowOf(client, id, a.branch2)).status).toBe('on_order');
      // A exceção inativa continua inativa.
      expect(await rowOf(client, id, a.branch1)).toMatchObject({ status: 'inactive', follows_network: false });
    });
  });

  it('reativar a rede marcando também as filiais que seguem a rede e uma exceção', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      await setStatus(client, id, false, [a.branch1], 'inactive');
      await setStatus(client, id, true, [], 'inactive');
      await reactivate(client, id, true, [a.branch1, a.branch2, a.branchFree], 'active', 'Voltou em todas');
      expect(await networkOf(client, id)).toBe('active');
      expect(await rowOf(client, id, a.branch2)).toMatchObject({ status: 'active', follows_network: true });
      expect(await rowOf(client, id, a.branchFree)).toMatchObject({ status: 'active', follows_network: true });
      expect(await rowOf(client, id, a.branch1)).toMatchObject({ status: 'active', follows_network: false });
    });
  });

  it('só reativa a rede inativa, e nunca para inativo', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      await fails(client, () => reactivate(client, id, true, []), 'FA616');
      await setStatus(client, id, true, [], 'inactive');
      await fails(client, () => reactivate(client, id, true, [], 'inactive'), 'FA615');
    });
  });

  it('a reativação da rede exige products.reactivate em todas as filiais', async () => {
    await inOwnerTransaction(async (client) => {
      const id = await create(client);
      await setStatus(client, id, true, [], 'inactive');
      const statusOnly = await userWith(client, ['products.status', 'products.view']);
      await setUser(client, statusOnly.id);
      await fails(client, () => reactivate(client, id, true, []), 'FA002');
    });
  });

  it('filial que segue a rede inativa não sai de inativo sem a reativação', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      await setStatus(client, id, true, [], 'inactive');
      await fails(client, () => setStatus(client, id, false, [a.branch1], 'active'), 'FA611');
      await reactivate(client, id, false, [a.branch1], 'active', 'Só nesta loja');
      expect(await rowOf(client, id, a.branch1)).toMatchObject({ status: 'active', follows_network: false });
      expect(await networkOf(client, id)).toBe('inactive');
    });
  });

  it('filial inativa voltando a seguir uma rede ativa é reativação', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      await setStatus(client, id, false, [a.branch1], 'inactive');
      await fails(client, () => setStatus(client, id, false, [a.branch1], null), 'FA611');
      await reactivate(client, id, false, [a.branch1], null, 'Volta ao padrão da rede');
      expect(await rowOf(client, id, a.branch1)).toMatchObject({ status: 'active', follows_network: true });
    });
  });

  it('não reativa a filial para seguir uma rede inativa', async () => {
    await asUser(a.admin.id, async (client) => {
      const id = await create(client);
      await setStatus(client, id, false, [a.branch1], 'inactive');
      await setStatus(client, id, true, [], 'inactive');
      await fails(client, () => reactivate(client, id, false, [a.branch1], null), 'FA615');
      // Seguir a rede inativa não é reativação: vale a ação comum.
      await setStatus(client, id, false, [a.branch1], null);
      expect(await rowOf(client, id, a.branch1)).toMatchObject({ status: 'inactive', follows_network: true });
    });
  });
});
