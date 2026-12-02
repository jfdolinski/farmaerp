import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setUser } from './helpers.mjs';

// Flow: cliente do pedido pelo CPF. A busca devolve o cadastro para o cliente conferir no Flow; a
// importação liga o orçamento ao cliente pelo CPF, cadastra quem não existe e junta o telefone e o
// endereço do pedido às listas do cliente, sem marcar principal e sem repetir.
let a;
let b;
let product;

const tag = () => randomBytes(4).toString('hex');
function gtin() {
  let base = '';
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base].reverse().reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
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
const asWorker = (fn, worker = 'flow') =>
  run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', $1, true)", [worker]), fn);
const asUser = (user, fn) => run((c) => setUser(c, user.id), fn);

const lookup = (document, branch = a.branch1.id, worker = 'flow') =>
  asWorker(async (c) => (await c.query('SELECT app.flow_customer_lookup($1, $2) AS r', [branch, document])).rows[0].r, worker);
const apply = (order, branch = a.branch1.id) =>
  asWorker(async (c) => (await c.query('SELECT app.flow_order_apply($1, $2::jsonb) AS r', [branch, JSON.stringify(order)])).rows[0].r);
const order = (customer, overrides = {}) => ({
  id: `FLW-${tag()}`, status: 'new', fulfillment: 'delivery', prepaid: false, delivery_address: 'Rua A, 50',
  customer, items: [{ barcode: product.barcode, quantity: '1' }], ...overrides,
});
const quoteCustomer = async (externalId) =>
  (await ownerPool.query("SELECT customer_id FROM quote WHERE source = 'flow' AND external_id = $1", [externalId])).rows[0]?.customer_id;
const byDocument = async (document, group = a.group.id) =>
  (await ownerPool.query('SELECT * FROM customer WHERE economic_group_id = $1 AND document = $2 AND deleted_at IS NULL', [group, document])).rows;
const phones = async (customerId) =>
  (await ownerPool.query('SELECT number, label, whatsapp, is_primary FROM customer_phone WHERE customer_id = $1 AND deleted_at IS NULL ORDER BY created_at, id', [customerId])).rows;
const addresses = async (customerId) =>
  (await ownerPool.query(
    `SELECT label, postal_code, street, street_number, complement, district, city, city_code, state, is_primary
       FROM customer_address WHERE customer_id = $1 AND deleted_at IS NULL ORDER BY created_at, id`, [customerId],
  )).rows;
// Cliente da loja com endereço e telefone principais (gravados nos campos da ficha, como o cadastro faz).
async function storeCustomer(document, group = a.group.id) {
  const { rows } = await ownerPool.query(
    `INSERT INTO customer (economic_group_id, person_type, document, name, email, phone, postal_code, street, street_number, district, city, state)
     VALUES ($1, 'individual', $2, 'Maria da Loja', 'maria@loja.com', '43999990000', '86160000', 'Rua da Loja', '10', 'Centro', 'Porecatu', 'PR')
     RETURNING *`, [group, document],
  );
  return rows[0];
}
const flowAddress = {
  postal_code: '86160-000', street: 'Rua Nova', number: '50', complement: null, district: 'Centro', city: 'Porecatu', state: 'pr',
};

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const barcode = gtin();
  const id = await asUser(a.admin, async (c) => {
    const { rows } = await c.query('SELECT app.create_product($1::jsonb) AS id', [JSON.stringify({ displayName: `Produto ${tag()}`, barcode })]);
    await c.query('SELECT app.set_product_price($1, NULL, 10, NULL)', [rows[0].id]);
    return rows[0].id;
  });
  product = { id, barcode };
});
afterAll(closePools);

describe('busca do cliente pelo CPF', () => {
  it('achou: código, nome, e-mail, telefones e endereços, sem marcar principal', async () => {
    const document = cpf();
    const customer = await storeCustomer(document);
    await ownerPool.query(
      "INSERT INTO customer_phone (economic_group_id, customer_id, label, number, whatsapp) VALUES ($1, $2, 'work', '4333334444', false)",
      [a.group.id, customer.id],
    );
    await ownerPool.query(
      `INSERT INTO customer_address (economic_group_id, customer_id, label, street, city, state, reference)
       VALUES ($1, $2, 'work', 'Av. Trabalho', 'Londrina', 'PR', 'Portão azul')`, [a.group.id, customer.id],
    );
    const found = await lookup(document);
    expect(found).toEqual({
      code: String(customer.code), name: 'Maria da Loja', email: 'maria@loja.com',
      phones: [
        { number: '43999990000', label: 'mobile', whatsapp: true },
        { number: '4333334444', label: 'work', whatsapp: false },
      ],
      addresses: [
        { label: 'home', postal_code: '86160000', street: 'Rua da Loja', number: '10', complement: null, district: 'Centro', city: 'Porecatu', state: 'PR', reference: null },
        { label: 'work', postal_code: null, street: 'Av. Trabalho', number: null, complement: null, district: null, city: 'Londrina', state: 'PR', reference: 'Portão azul' },
      ],
    });
    expect(JSON.stringify(found)).not.toContain('primary');
    // Telefone e endereço apagados não saem.
    await ownerPool.query("UPDATE customer_phone SET deleted_at = now() WHERE customer_id = $1 AND number = '4333334444'", [customer.id]);
    await ownerPool.query("UPDATE customer_address SET deleted_at = now() WHERE customer_id = $1 AND label = 'work'", [customer.id]);
    expect(await lookup(document)).toMatchObject({ phones: [{ number: '43999990000' }], addresses: [{ street: 'Rua da Loja' }] });
  });

  it('sem telefone nem endereço: listas vazias', async () => {
    const document = cpf();
    const { rows } = await ownerPool.query(
      "INSERT INTO customer (economic_group_id, person_type, document, name) VALUES ($1, 'individual', $2, 'Só nome') RETURNING code", [a.group.id, document],
    );
    expect(await lookup(document)).toEqual({ code: String(rows[0].code), name: 'Só nome', email: null, phones: [], addresses: [] });
  });

  it('não achou: inexistente, apagado, de outro grupo ou CPF com dígito errado', async () => {
    expect(await lookup(cpf())).toBeNull();
    const deleted = cpf();
    const customer = await storeCustomer(deleted);
    await ownerPool.query('UPDATE customer SET deleted_at = now() WHERE id = $1', [customer.id]);
    expect(await lookup(deleted)).toBeNull();
    const foreign = cpf();
    await storeCustomer(foreign, b.group.id);
    expect(await lookup(foreign)).toBeNull();
    expect(await lookup(foreign, b.branch1.id)).toMatchObject({ name: 'Maria da Loja' });
    expect(await lookup('12345678900')).toBeNull();
  });

  it('CPF fora do formato, filial desconhecida e fora da rotina do Flow são recusados', async () => {
    for (const bad of [null, '', '1234567890', '123456789012', '529.982.247-25', '5299822472a', ' 52998224725']) {
      await expect(lookup(bad)).rejects.toSatisfy(hasCode('FA005'));
    }
    await expect(lookup(cpf(), '01900000-0000-7000-8000-000000000000')).rejects.toSatisfy(hasCode('FA006'));
    await expect(lookup(cpf(), a.branch1.id, 'outra')).rejects.toSatisfy(hasCode('FA002'));
  });
});

describe('cliente na importação do pedido', () => {
  it('found false: cadastra com nome, e-mail, telefone e endereço, sem principal; repetido não duplica', async () => {
    const document = cpf();
    // CEP que a base da rede já conhece: o endereço ganha o código do município (IBGE).
    const postal = `9${String(randomInt(10_000_000)).padStart(7, '0')}`;
    await ownerPool.query(
      "INSERT INTO postal_code (postal_code, city, city_code, state, source) VALUES ($1, 'Porecatu', '4120002', 'PR', 'viacep')", [postal],
    );
    const data = order({
      name: ' Maria Souza ', document, phone: '(43) 99999-8888', email: ' Maria@Exemplo.com ', code: null, found: false,
      address: { ...flowAddress, postal_code: postal },
    });
    expect(await apply(data)).toMatchObject({ result: 'created' });
    const [customer] = await byDocument(document);
    expect(customer).toMatchObject({
      person_type: 'individual', name: 'Maria Souza', email: 'maria@exemplo.com',
      phone: null, street: null, city: null, postal_code: null,
    });
    expect(await quoteCustomer(data.id)).toBe(customer.id);
    expect(await phones(customer.id)).toEqual([{ number: '43999998888', label: 'mobile', whatsapp: true, is_primary: false }]);
    expect(await addresses(customer.id)).toEqual([{
      label: 'home', postal_code: postal, street: 'Rua Nova', street_number: '50', complement: null, district: 'Centro',
      city: 'Porecatu', city_code: '4120002', state: 'PR', is_primary: false,
    }]);
    // O mesmo pedido de novo (antes do ack) e outro pedido igual: nem cliente, nem telefone, nem endereço repetidos.
    expect(await apply(data)).toMatchObject({ result: 'created' });
    const other = order({ ...data.customer, name: 'Outro Nome', email: 'outro@exemplo.com', address: { ...flowAddress, postal_code: postal, street: 'RUA NOVA', district: 'centro' } });
    await apply(other);
    expect(await byDocument(document)).toHaveLength(1);
    expect(await quoteCustomer(other.id)).toBe(customer.id);
    expect(await phones(customer.id)).toHaveLength(1);
    expect(await addresses(customer.id)).toHaveLength(1);
    // O cadastro existente não muda de nome nem de e-mail.
    expect((await byDocument(document))[0]).toMatchObject({ name: 'Maria Souza', email: 'maria@exemplo.com' });
  });

  it('found true: liga ao cliente da loja; telefone e endereço novos entram na lista, os principais ficam', async () => {
    const document = cpf();
    const customer = await storeCustomer(document);
    const data = order({
      name: 'Nome no Flow', document, phone: '43988887777', email: 'outro@flow.com', code: String(customer.code), found: true, address: flowAddress,
    });
    await apply(data);
    expect(await quoteCustomer(data.id)).toBe(customer.id);
    expect((await byDocument(document))[0]).toMatchObject({
      name: 'Maria da Loja', email: 'maria@loja.com', phone: '43999990000', street: 'Rua da Loja',
    });
    expect(await phones(customer.id)).toEqual([
      { number: '43999990000', label: 'mobile', whatsapp: true, is_primary: true },
      { number: '43988887777', label: 'mobile', whatsapp: true, is_primary: false },
    ]);
    expect((await addresses(customer.id)).map((x) => [x.street, x.is_primary])).toEqual([['Rua da Loja', true], ['Rua Nova', false]]);
    // Telefone e endereço que o cliente já tem (o principal, com outra grafia): nada repete.
    const same = order({
      ...data.customer, phone: '43 99999-0000',
      address: { postal_code: '86160000', street: 'rua da loja', number: '10', complement: '', district: 'CENTRO', city: 'Porecatu', state: 'PR' },
    });
    await apply(same);
    expect(await phones(customer.id)).toHaveLength(2);
    expect(await addresses(customer.id)).toHaveLength(2);
    // Outro número na mesma rua (o cliente mudou no Flow): entra como outro endereço.
    await apply(order({ ...data.customer, address: { ...flowAddress, number: '52' } }));
    expect((await addresses(customer.id)).map((x) => [x.street, x.street_number])).toEqual([['Rua da Loja', '10'], ['Rua Nova', '50'], ['Rua Nova', '52']]);
  });

  it('found true com código de outro cliente ou inexistente: vale o CPF', async () => {
    const document = cpf();
    const customer = await storeCustomer(document);
    const someone = await storeCustomer(cpf());
    const wrongCode = order({ name: 'X', document, code: String(someone.code), found: true });
    await apply(wrongCode);
    expect(await quoteCustomer(wrongCode.id)).toBe(customer.id);
    // Código de outro cliente e CPF sem cadastro: cadastra pelo CPF.
    const fresh = cpf();
    const missing = order({ name: 'Cliente Novo', document: fresh, code: String(someone.code), found: true });
    await apply(missing);
    const [created] = await byDocument(fresh);
    expect(created).toMatchObject({ name: 'Cliente Novo' });
    expect(await quoteCustomer(missing.id)).toBe(created.id);
  });

  it('found null: procura pelo CPF; sem cadastro, cadastra', async () => {
    const document = cpf();
    const customer = await storeCustomer(document);
    const known = order({ name: 'Y', document, found: null });
    await apply(known);
    expect(await quoteCustomer(known.id)).toBe(customer.id);
    // Sem nome no pedido: o cadastro existente vale; sem cadastro, ninguém é criado.
    const nameless = order({ document, found: null });
    await apply(nameless);
    expect(await quoteCustomer(nameless.id)).toBe(customer.id);
    const freshNameless = cpf();
    const noName = order({ document: freshNameless, found: false });
    await apply(noName);
    expect(await quoteCustomer(noName.id)).toBeNull();
    expect(await byDocument(freshNameless)).toHaveLength(0);
    const fresh = cpf();
    const unknown = order({ name: 'Cliente Sem Busca', document: fresh, phone: '4333332222', found: null });
    await apply(unknown);
    const [created] = await byDocument(fresh);
    expect(created).toMatchObject({ name: 'Cliente Sem Busca', phone: null });
    expect(await phones(created.id)).toEqual([{ number: '4333332222', label: 'home', whatsapp: false, is_primary: false }]);
    expect(await quoteCustomer(unknown.id)).toBe(created.id);
  });

  it('dois pedidos do mesmo CPF novo ao mesmo tempo (lojas diferentes): um cliente só', async () => {
    await ownerPool.query("UPDATE product_branch_status SET status = 'active' WHERE product_id = $1 AND branch_id = $2", [product.id, a.branch2.id]);
    const document = cpf();
    const first = order({ name: 'Corrida', document, found: false });
    const second = order({ name: 'Corrida', document, found: false });
    const one = await appPool.connect();
    const two = await appPool.connect();
    try {
      for (const c of [one, two]) {
        await c.query('BEGIN');
        await c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'flow', true)");
      }
      await one.query('SELECT app.flow_order_apply($1, $2::jsonb)', [a.branch1.id, JSON.stringify(first)]);
      // A segunda espera o índice do CPF; quando a primeira grava, acha o cliente dela.
      const pending = two.query('SELECT app.flow_order_apply($1, $2::jsonb) AS r', [a.branch2.id, JSON.stringify(second)]);
      await new Promise((resolve) => { setTimeout(resolve, 300); });
      await one.query('COMMIT');
      expect((await pending).rows[0].r).toMatchObject({ result: 'created' });
      await two.query('COMMIT');
    } finally {
      one.release();
      two.release();
    }
    const customers = await byDocument(document);
    expect(customers).toHaveLength(1);
    expect(await quoteCustomer(first.id)).toBe(customers[0].id);
    expect(await quoteCustomer(second.id)).toBe(customers[0].id);
  });

  it('sem documento segue sem cliente; cancelado não cadastra nada', async () => {
    const noDocument = order({ name: 'Sem CPF', document: null, phone: '43999997777', found: null });
    expect(await apply(noDocument)).toMatchObject({ result: 'created' });
    expect(await quoteCustomer(noDocument.id)).toBeNull();
    const document = cpf();
    const cancelled = order({ name: 'Cancelado', document, found: false, address: flowAddress }, { status: 'cancelled' });
    expect(await apply(cancelled)).toMatchObject({ result: 'cancelled' });
    expect(await byDocument(document)).toHaveLength(0);
  });

  it('dado recusado fica de fora; o cliente e o pedido seguem', async () => {
    const document = cpf();
    const data = order({
      name: 'Dados Ruins', document, phone: '123', email: 'sem-arroba', found: false,
      address: { ...flowAddress, postal_code: '123', state: 'XX' },
    });
    expect(await apply(data)).toMatchObject({ result: 'created' });
    const [customer] = await byDocument(document);
    expect(customer).toMatchObject({ name: 'Dados Ruins', email: null });
    expect(await quoteCustomer(data.id)).toBe(customer.id);
    expect(await phones(customer.id)).toEqual([]);
    expect(await addresses(customer.id)).toEqual([]);
    // Campo longo demais: o endereço sai; CEP inválido: o endereço entra sem CEP.
    const longStreet = order({ ...data.customer, address: { ...flowAddress, street: 'R'.repeat(151) } });
    await apply(longStreet);
    expect(await addresses(customer.id)).toEqual([]);
    const badPostal = order({ ...data.customer, address: { ...flowAddress, postal_code: '1234' } });
    await apply(badPostal);
    expect(await addresses(customer.id)).toMatchObject([{ street: 'Rua Nova', postal_code: null, city_code: null }]);
    // Sem rua, cidade ou UF: não há endereço. Endereço que não é objeto: ignorado.
    for (const address of [{ ...flowAddress, street: null }, { ...flowAddress, city: ' ' }, { ...flowAddress, state: null }, 'Rua A, 1', [flowAddress]]) {
      await apply(order({ ...data.customer, address, phone: null }));
    }
    expect(await addresses(customer.id)).toHaveLength(1);
    // Nome longo demais: o contato do orçamento recusa o pedido (como antes), e nenhum cliente é cadastrado.
    const longDocument = cpf();
    expect(await apply(order({ name: 'N'.repeat(151), document: longDocument, found: false }))).toMatchObject({ result: 'rejected' });
    expect(await byDocument(longDocument)).toHaveLength(0);
  });
});
