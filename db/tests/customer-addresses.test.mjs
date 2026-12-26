import { randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// D1: vários endereços (Casa, Trabalho, Outro) e telefones (Celular, Casa, Trabalho, Outro, com
// WhatsApp) por cliente, com um principal espelhado nos campos do cadastro; base de CEPs da rede.
let a;
let b;
let cashier;
let viewer;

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
const cep = () => String(randomInt(10_000_000, 99_999_999));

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
const asTerminal = (terminal, sql, params) => run((c) => setTerminal(c, terminal.id), sql, params);
const asWorker = (worker, sql, params) =>
  run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', $1, true)", [worker]), sql, params);

const newCustomer = async (data = {}) => (await asUser(a.admin, 'SELECT app.create_customer($1::jsonb) AS id', [JSON.stringify({
  personType: 'individual', name: `Cliente ${randomInt(1e6)}`, document: cpf(), ...data,
})]))[0].id;
const row = async (id) => (await ownerPool.query('SELECT * FROM customer WHERE id = $1', [id])).rows[0];
const contacts = async (id, user = a.admin) => (await asUser(user, 'SELECT app.customer_contacts($1) AS c', [id]))[0].c;
const saveAddress = (customerId, data, id = null, user = a.admin) =>
  asUser(user, 'SELECT app.save_customer_address($1, $2, $3::jsonb) AS id', [customerId, id, JSON.stringify(data)]).then((r) => r[0].id);
const savePhone = (customerId, data, id = null, user = a.admin) =>
  asUser(user, 'SELECT app.save_customer_phone($1, $2, $3::jsonb) AS id', [customerId, id, JSON.stringify(data)]).then((r) => r[0].id);
const remove = (kind, id, user = a.admin) => asUser(user, 'SELECT app.remove_customer_contact($1, $2)', [kind, id]);
const home = (extra = {}) => ({
  label: 'home', postalCode: '80010-000', street: ' Rua das Flores ', streetNumber: '100', complement: 'ap 12', district: 'Centro',
  city: 'Curitiba', cityCode: '4106902', state: 'pr', reference: 'Portão azul', ...extra,
});

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const make = async (roleName, branch) => {
    const { rows: [user] } = await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `${roleName} ${randomInt(1e6)}`]);
    const { rows: [role] } = await ownerPool.query('SELECT * FROM role WHERE economic_group_id = $1 AND name = $2', [a.group.id, roleName]);
    await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, branch.id]);
    await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, branch.id]);
    return user;
  };
  cashier = await make('OPERADOR DE CAIXA', a.branch1);
  viewer = cashier;
});
afterAll(closePools);

describe('endereços e telefones do cliente', () => {
  it('o endereço e o telefone do cadastro viram os principais e o principal volta para o cadastro', async () => {
    const id = await newCustomer({ phone: '(41) 99999-0000', postalCode: '80010000', street: 'Rua Velha', streetNumber: '1', city: 'Curitiba', state: 'PR' });
    let c = await contacts(id);
    expect(c.addresses).toEqual([expect.objectContaining({ label: 'home', street: 'RUA VELHA', street_number: '1', city: 'CURITIBA', state: 'PR', is_primary: true })]);
    expect(c.phones).toEqual([expect.objectContaining({ label: 'mobile', number: '41999990000', whatsapp: true, is_primary: true })]);

    // Trabalho como novo principal: o cadastro passa a ter o do trabalho; a casa fica na lista.
    const work = await saveAddress(id, home({ label: 'work', street: 'Av. Sete', streetNumber: '700', isPrimary: true, reference: null }));
    c = await contacts(id);
    expect(c.addresses.map((x) => [x.label, x.is_primary])).toEqual([['work', true], ['home', false]]);
    expect(await row(id)).toMatchObject({ street: 'AV. SETE', street_number: '700', postal_code: '80010000', state: 'PR', district: 'CENTRO', complement: 'AP 12' });

    // Telefone fixo novo, depois principal; o celular continua na lista.
    const fixed = await savePhone(id, { label: 'home', number: '(41) 3333-4444' });
    expect((await row(id)).phone).toBe('41999990000');
    await savePhone(id, { label: 'home', number: '4133334444', isPrimary: true }, fixed);
    expect((await row(id)).phone).toBe('4133334444');
    expect((await contacts(id)).phones.map((p) => [p.number, p.is_primary, p.whatsapp])).toEqual([['4133334444', true, false], ['41999990000', false, true]]);

    // Alterar o principal sem marcar de novo continua principal (com outros na lista).
    await saveAddress(id, home({ label: 'work', street: 'Av. Sete', streetNumber: '701' }), work);
    expect((await contacts(id)).addresses.map((x) => [x.label, x.street_number, x.is_primary])).toEqual([['work', '701', true], ['home', '1', false]]);
    expect((await row(id)).street_number).toBe('701');

    // O cadastro antigo mandando um telefone que já está na lista: ele vira o principal.
    await asUser(a.admin, 'SELECT app.update_customer($1, $2::jsonb)', [id, JSON.stringify({ personType: 'individual', name: (await row(id)).name, document: (await row(id)).document, phone: '41999990000' })]);
    expect((await contacts(id)).phones.map((p) => [p.number, p.is_primary])).toEqual([['41999990000', true], ['4133334444', false]]);
    expect((await row(id)).phone).toBe('41999990000');
    await savePhone(id, { label: 'home', number: '4133334444', isPrimary: true }, fixed);

    // Tirar o principal: o mais antigo que sobrou vira principal e vai para o cadastro.
    await remove('address', work);
    expect((await contacts(id)).addresses.map((x) => [x.label, x.is_primary])).toEqual([['home', true]]);
    expect((await row(id)).street).toBe('RUA VELHA');
    await remove('phone', fixed);
    expect((await row(id)).phone).toBe('41999990000');
    // Exclusão lógica: a linha continua lá.
    expect((await ownerPool.query('SELECT deleted_at IS NOT NULL AS gone FROM customer_address WHERE id = $1', [work])).rows[0].gone).toBe(true);
  });

  it('o primeiro endereço e telefone já são os principais; alterar mantém o principal; o cadastro antigo só mexe no que vem', async () => {
    const id = await newCustomer();
    expect(await contacts(id)).toEqual({ addresses: [], phones: [], socials: [] });
    const first = await saveAddress(id, home());
    expect((await contacts(id)).addresses[0]).toMatchObject({ id: first, is_primary: true, street: 'RUA DAS FLORES', state: 'PR', postal_code: '80010000', reference: 'PORTÃO AZUL' });
    expect(await row(id)).toMatchObject({ street: 'RUA DAS FLORES', city: 'CURITIBA', city_code: '4106902' });
    await saveAddress(id, home({ streetNumber: '200' }), first);
    expect((await contacts(id)).addresses[0]).toMatchObject({ street_number: '200', is_primary: true });
    expect((await row(id)).street_number).toBe('200');
    await savePhone(id, { label: 'mobile', number: '41988887777', whatsapp: true });
    expect((await row(id)).phone).toBe('41988887777');

    // Alterar o cadastro sem mandar endereço e telefone não apaga nada.
    const before = await row(id);
    await asUser(a.admin, 'SELECT app.update_customer($1, $2::jsonb)', [id, JSON.stringify({ personType: 'individual', name: 'Nome Novo', document: before.document })]);
    expect(await row(id)).toMatchObject({ name: 'NOME NOVO', street: 'RUA DAS FLORES', phone: '41988887777' });
    expect((await contacts(id)).addresses).toHaveLength(1);
    // Mandando o endereço pelo cadastro antigo, o principal muda junto.
    await asUser(a.admin, 'SELECT app.update_customer($1, $2::jsonb)', [id, JSON.stringify({
      personType: 'individual', name: 'Nome Novo', document: before.document, street: 'Rua Trocada', city: 'Curitiba', state: 'PR', phone: '4130302020',
    })]);
    const after = await contacts(id);
    // Só o que veio muda; o resto do endereço principal fica.
    expect(after.addresses).toEqual([expect.objectContaining({ street: 'RUA TROCADA', street_number: '200', is_primary: true })]);
    expect(after.phones.map((p) => [p.number, p.is_primary])).toEqual([['4130302020', true], ['41988887777', false]]);
    // Apagando o endereço pelo cadastro antigo, o principal sai.
    await asUser(a.admin, 'SELECT app.update_customer($1, $2::jsonb)', [id, JSON.stringify({
      personType: 'individual', name: 'Nome Novo', document: before.document, street: null, city: null, state: null, phone: null,
    })]);
    expect((await contacts(id)).addresses).toEqual([]);
    expect((await contacts(id)).phones.every((p) => !p.is_primary)).toBe(true);
  });

  it('valida o endereço e o telefone, não repete o telefone e respeita a permissão e o grupo', async () => {
    const id = await newCustomer();
    await expect(saveAddress(id, home({ street: '' }))).rejects.toSatisfy(hasCode('FA676'));
    await expect(saveAddress(id, home({ state: 'XX' }))).rejects.toSatisfy(hasCode('FA676'));
    await expect(saveAddress(id, home({ label: 'praia' }))).rejects.toSatisfy(hasCode('FA676'));
    await expect(saveAddress(id, home({ postalCode: '123' }))).rejects.toSatisfy(hasCode('FA676'));
    await expect(saveAddress(id, 'texto')).rejects.toSatisfy(hasCode('FA676'));
    await expect(savePhone(id, { number: '123' })).rejects.toSatisfy(hasCode('FA677'));
    await expect(savePhone(id, { label: 'mobile' })).rejects.toSatisfy(hasCode('FA677'));
    await expect(savePhone(id, { label: 'fax', number: '4133334444' })).rejects.toSatisfy(hasCode('FA677'));
    await savePhone(id, { number: '4133334444' });
    await expect(savePhone(id, { number: '(41) 3333-4444' })).rejects.toSatisfy(hasCode('FA679'));
    // Sem customers.manage, de outro grupo, ou id que não é do cliente.
    await expect(saveAddress(id, home(), null, cashier)).rejects.toSatisfy(hasCode('FA002'));
    await expect(saveAddress(id, home(), null, b.admin)).rejects.toSatisfy(hasCode('FA006'));
    await expect(remove('address', (await saveAddress(id, home())), b.admin)).rejects.toSatisfy(hasCode('FA006'));
    const other = await newCustomer();
    const foreign = await saveAddress(other, home());
    await expect(saveAddress(id, home(), foreign)).rejects.toSatisfy(hasCode('FA006'));
    await expect(remove('outro', foreign)).rejects.toSatisfy(hasCode('FA006'));
    // A lista só aparece no próprio grupo; a tabela não é lida de outro grupo.
    expect(await contacts(id, b.admin)).toBeNull();
    expect((await asUser(b.admin, 'SELECT count(*)::int AS n FROM customer_address WHERE customer_id = $1', [id]))[0].n).toBe(0);
    expect((await asUser(a.admin, 'SELECT count(*)::int AS n FROM customer_address WHERE customer_id = $1', [id]))[0].n).toBe(1);
    expect(await contacts(id, viewer)).toBeNull();
  });

  it('no caixa, quem cadastra cliente inclui endereço e telefone; o cliente volta com a lista e fica no terminal', async () => {
    const id = await newCustomer();
    const data = (await asTerminal(a.terminal1, 'SELECT app.pdv_save_customer_contact($1, $2, $3, $4, $5::jsonb) AS d',
      [cashier.id, id, 'address', null, JSON.stringify(home({ label: 'other' }))]))[0].d;
    expect(data.addresses).toEqual([expect.objectContaining({ label: 'other', street: 'RUA DAS FLORES', is_primary: true })]);
    expect(data.street).toBe('RUA DAS FLORES');
    const withPhone = (await asTerminal(a.terminal1, 'SELECT app.pdv_save_customer_contact($1, $2, $3, $4, $5::jsonb) AS d',
      [cashier.id, id, 'phone', null, JSON.stringify({ label: 'work', number: '4130001111' })]))[0].d;
    expect(withPhone.phones).toEqual([expect.objectContaining({ label: 'work', number: '4130001111', is_primary: true })]);
    expect((await ownerPool.query('SELECT count(*)::int AS n FROM pdv_customer_cache WHERE customer_id = $1 AND terminal_id = $2', [id, a.terminal1.id])).rows[0].n).toBe(1);
    // O caixa recebe o cliente de novo na sincronização, mesmo quando só muda um contato que não é o principal.
    await ownerPool.query("UPDATE sync_change SET deleted_at = now() WHERE entity = 'customer' AND entity_id = $1 AND deleted_at IS NULL", [id]);
    await asTerminal(a.terminal1, 'SELECT app.pdv_save_customer_contact($1, $2, $3, $4, $5::jsonb)', [cashier.id, id, 'phone', null, JSON.stringify({ label: 'other', number: '4130009999' })]);
    expect((await ownerPool.query("SELECT count(*)::int AS n FROM sync_change WHERE entity = 'customer' AND entity_id = $1 AND deleted_at IS NULL", [id])).rows[0].n).toBe(1);
    // Sem a permissão na filial, outro tipo, ou cliente de outro grupo.
    await expect(asTerminal(a.terminal2, 'SELECT app.pdv_save_customer_contact($1, $2, $3, $4, $5::jsonb)', [cashier.id, id, 'phone', null, '{"number":"4130002222"}']))
      .rejects.toSatisfy(hasCode('FA002'));
    await expect(asTerminal(a.terminal1, 'SELECT app.pdv_save_customer_contact($1, $2, $3, $4, $5::jsonb)', [cashier.id, id, 'email', null, '{}']))
      .rejects.toSatisfy(hasCode('FA005'));
    const foreign = (await asUser(b.admin, 'SELECT app.create_customer($1::jsonb) AS id', [JSON.stringify({ personType: 'individual', name: 'De Fora', document: cpf() })]))[0].id;
    await expect(asTerminal(a.terminal1, 'SELECT app.pdv_save_customer_contact($1, $2, $3, $4, $5::jsonb)', [cashier.id, foreign, 'phone', null, '{"number":"4130002222"}']))
      .rejects.toSatisfy(hasCode('FA006'));
  });
});

describe('base de CEPs', () => {
  it('nasce com os endereços cadastrados e aprende com os novos; acha pelo CEP e a rua pelo nome', async () => {
    const code = cep();
    const id = await newCustomer();
    await saveAddress(id, home({ postalCode: code, street: 'Rua Doutor Pedrosa', district: 'Batel' }));
    expect(await asUser(a.admin, 'SELECT app.postal_code_find($1) AS p', [`${code.slice(0, 5)}-${code.slice(5)}`]).then((r) => r[0].p)).toEqual({
      postal_code: code, street: 'RUA DOUTOR PEDROSA', district: 'BATEL', city: 'CURITIBA', city_code: '4106902', state: 'PR',
    });
    // O que já está na base não é trocado pelo cadastro.
    const other = await newCustomer();
    await saveAddress(other, home({ postalCode: code, street: 'Outra Rua' }));
    expect((await asUser(a.admin, 'SELECT app.postal_code_find($1) AS p', [code]))[0].p.street).toBe('RUA DOUTOR PEDROSA');
    // Rua pelo nome, sem acento e por partes; precisa de 3 letras; só na cidade pedida.
    const found = (await asTerminal(a.terminal1, 'SELECT app.postal_code_search($1, $2) AS r', ['4106902', 'xyz pedr']))[0].r;
    expect(found).toEqual([]);
    const byName = (await asTerminal(a.terminal1, 'SELECT app.postal_code_search($1, $2) AS r', ['4106902', 'doutor pédro']))[0].r;
    expect(byName.find((p) => p.postal_code === code)).toMatchObject({ street: 'RUA DOUTOR PEDROSA', district: 'BATEL' });
    expect((await asTerminal(a.terminal1, 'SELECT app.postal_code_search($1, $2) AS r', ['3550308', 'doutor pedro']))[0].r.find((p) => p.postal_code === code)).toBeUndefined();
    expect((await asTerminal(a.terminal1, 'SELECT app.postal_code_search($1, $2) AS r', ['4106902', 'do']))[0].r).toEqual([]);
    expect((await asUser(a.admin, 'SELECT app.postal_code_find($1) AS p', ['00000001']))[0].p).toBeNull();
  });

  it('só a rotina de CEP grava o que o ViaCEP respondeu, e troca o que veio do cadastro', async () => {
    const code = cep();
    const answer = { postal_code: code, street: 'Rua do ViaCEP', district: 'Água Verde', city: 'Curitiba', city_code: '4106902', state: 'pr' };
    await expect(asUser(a.admin, 'SELECT app.postal_code_save($1::jsonb)', [JSON.stringify(answer)])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asWorker('flow', 'SELECT app.postal_code_save($1::jsonb)', [JSON.stringify(answer)])).rejects.toSatisfy(hasCode('FA002'));
    await asWorker('postal', 'SELECT app.postal_code_save($1::jsonb)', [JSON.stringify(answer)]);
    expect((await ownerPool.query('SELECT street, district, state, source FROM postal_code WHERE postal_code = $1', [code])).rows[0])
      .toEqual({ street: 'Rua do ViaCEP', district: 'Água Verde', state: 'PR', source: 'viacep' });
    await asWorker('postal', 'SELECT app.postal_code_save($1::jsonb)', [JSON.stringify({ ...answer, street: 'Rua Corrigida' })]);
    expect((await ownerPool.query('SELECT count(*)::int AS n, max(street) AS street FROM postal_code WHERE postal_code = $1', [code])).rows[0])
      .toEqual({ n: 1, street: 'Rua Corrigida' });
    await expect(asWorker('postal', 'SELECT app.postal_code_save($1::jsonb)', [JSON.stringify({ ...answer, postal_code: '1' })])).rejects.toSatisfy(hasCode('FA678'));
    await expect(asWorker('postal', 'SELECT app.postal_code_save($1::jsonb)', ['"x"'])).rejects.toSatisfy(hasCode('FA678'));
  });
});

describe('CEPs da cidade no caixa', () => {
  it('o caixa baixa os CEPs da cidade da loja aos poucos, pelo que mudou', async () => {
    await ownerPool.query("UPDATE branch SET city_code = '4106902', city = 'Curitiba' WHERE id = $1", [a.branch1.id]);
    await ownerPool.query("UPDATE branch SET city_code = NULL WHERE id = $1", [a.branch2.id]);
    const codes = [cep(), cep(), cep()];
    for (const [i, code] of codes.entries()) {
      await asWorker('postal', 'SELECT app.postal_code_save($1::jsonb)', [JSON.stringify({ postal_code: code, street: `Rua Caixa ${i}`, city: 'Curitiba', city_code: '4106902', state: 'PR' })]);
    }
    await asWorker('postal', 'SELECT app.postal_code_save($1::jsonb)', [JSON.stringify({ postal_code: cep(), street: 'Rua de Outra Cidade', city: 'São Paulo', city_code: '3550308', state: 'SP' })]);
    const page = (after = null, id = null, limit = 2000) =>
      asTerminal(a.terminal1, 'SELECT * FROM app.pdv_postal_codes($1, $2, $3)', [after, id, limit]);
    const all = await page();
    expect(all.every((p) => p.city_code === '4106902')).toBe(true);
    expect(codes.every((code) => all.some((p) => p.postal_code === code))).toBe(true);
    // Em partes: do último devolvido em diante, sem repetir.
    const first = await page(null, null, 1);
    expect(first).toHaveLength(1);
    const rest = await page(first[0].updated_at, first[0].id);
    expect(rest.length).toBe(all.length - 1);
    expect(rest.some((p) => p.id === first[0].id)).toBe(false);
    const last = all.at(-1);
    expect(await page(last.updated_at, last.id)).toEqual([]);
    // O que muda volta na próxima vez.
    await asWorker('postal', 'SELECT app.postal_code_save($1::jsonb)', [JSON.stringify({ postal_code: codes[0], street: 'Rua Renomeada', city: 'Curitiba', city_code: '4106902', state: 'PR' })]);
    expect((await page(last.updated_at, last.id)).map((p) => [p.postal_code, p.street])).toEqual([[codes[0], 'Rua Renomeada']]);
    // Loja sem código da cidade: nada; fora do terminal: recusa.
    expect(await asTerminal(a.terminal2, 'SELECT * FROM app.pdv_postal_codes(NULL, NULL, 10)')).toEqual([]);
    await expect(asUser(a.admin, 'SELECT * FROM app.pdv_postal_codes(NULL, NULL, 10)')).rejects.toThrow();
  });
});
