// Endereços e telefones do cliente e a consulta de CEP contra o banco real, com um ViaCEP falso.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import { Writable } from 'node:stream';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { AppLogger, createPinoLogger } from './../src/observability/app-logger.js';
import { PostalCodeService } from './../src/postal/postal-code.service.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any
type Method = 'get' | 'post' | 'patch' | 'put' | 'delete';

function cpf(): string {
  const base = Array.from({ length: 9 }, () => randomInt(10));
  if (new Set(base).size === 1) base[0] = (base[0] + 1) % 10;
  const digit = (digits: number[]) => {
    const total = digits.reduce((sum, d, i) => sum + d * (digits.length + 1 - i), 0);
    const rest = (total * 10) % 11;
    return rest === 10 ? 0 : rest;
  };
  const first = digit(base);
  return [...base, first, digit([...base, first])].join('');
}
const cep = () => String(randomInt(10_000_000, 99_999_999));

describe('endereços, telefones e CEP contra o banco real', () => {
  let app: INestApplication<App>;
  let postal: PostalCodeService;
  const sessions = new Map<string, string>();
  const logLines: string[] = [];
  // O ViaCEP falso: o que foi pedido e o que responde.
  const asked: string[] = [];
  let answer: (url: string) => Response | Promise<Response> = () => new Response('{"erro": true}', { status: 200 });

  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: Method, path: string, email = ADMIN) =>
    request(app.getHttpServer())[method](path).set('X-Forwarded-For', newIp()).set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const json = (body: unknown) => new Response(JSON.stringify(body), { status: 200, headers: { 'Content-Type': 'application/json' } });

  beforeAll(async () => {
    const destination = new Writable({
      write(chunk: Buffer, _encoding, callback) {
        logLines.push(chunk.toString());
        callback();
      },
    });
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] })
      .overrideProvider(AppLogger).useValue(new AppLogger(createPinoLogger(destination))).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    postal = app.get(PostalCodeService);
    postal.useViaCep('https://viacep.test/ws', async (url) => {
      asked.push(url);
      return answer(url);
    });
    for (const email of [ADMIN, OPERATOR]) {
      const response = await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', newIp())
        .send({ email, password: PASSWORD }).expect(200);
      sessions.set(email, (response.body as Json).token as string);
    }
  });

  afterAll(async () => {
    postal.useViaCep(null);
    await app.close();
  });

  it('cadastra, altera, marca principal e tira endereços e telefones; o cadastro só mexe no que vem', async () => {
    const created = (await call('post', '/admin/customers').send({
      personType: 'individual', document: cpf(), name: 'Cliente Endereços', phone: '41999990000', street: 'Rua A', city: 'Curitiba', state: 'PR',
    }).expect(201)).body as Json;
    const id = created.id as string;
    let contacts = (await call('get', `/admin/customers/${id}/contacts`).expect(200)).body as Json;
    expect(contacts.addresses).toEqual([expect.objectContaining({ street: 'RUA A', is_primary: true, label: 'home' })]);
    expect(contacts.phones).toEqual([expect.objectContaining({ number: '41999990000', label: 'mobile', whatsapp: true })]);

    const work = ((await call('post', `/admin/customers/${id}/addresses`).send({
      label: 'work', postalCode: '80010-000', street: 'Av. B', streetNumber: '10', city: 'Curitiba', cityCode: '4106902', state: 'PR',
      reference: 'Prédio azul', isPrimary: true,
    }).expect(201)).body as Json).id as string;
    await call('put', `/admin/customers/${id}/addresses/${work}`).send({
      label: 'work', street: 'Av. B', streetNumber: '20', city: 'Curitiba', state: 'PR',
    }).expect(200);
    const phone = ((await call('post', `/admin/customers/${id}/phones`).send({ label: 'work', number: '(41) 3030-4040' }).expect(201)).body as Json).id as string;
    contacts = (await call('get', `/admin/customers/${id}/contacts`).expect(200)).body as Json;
    expect(contacts.addresses.map((a: Json) => [a.label, a.street_number, a.is_primary])).toEqual([['work', '20', true], ['home', null, false]]);
    expect(contacts.phones.map((p: Json) => [p.number, p.is_primary])).toEqual([['41999990000', true], ['4130304040', false]]);
    expect(((await call('get', `/admin/customers/${id}`).expect(200)).body as Json).street).toBe('AV. B');

    // Alterar a ficha sem endereço e telefone não apaga nada.
    const detail = (await call('get', `/admin/customers/${id}`).expect(200)).body as Json;
    await call('patch', `/admin/customers/${id}`).send({ personType: 'individual', document: detail.document, name: 'Outro Nome' }).expect(200);
    expect((await call('get', `/admin/customers/${id}`).expect(200)).body).toMatchObject({ name: 'OUTRO NOME', street: 'AV. B', phone: '41999990000' });

    await call('delete', `/admin/customers/${id}/addresses/${work}`).expect(200);
    await call('delete', `/admin/customers/${id}/phones/${phone}`).expect(200);
    contacts = (await call('get', `/admin/customers/${id}/contacts`).expect(200)).body as Json;
    expect(contacts.addresses.map((a: Json) => [a.street, a.is_primary])).toEqual([['RUA A', true]]);
    expect(contacts.phones).toHaveLength(1);

    // Redes sociais: como foi digitado; repetida, vazia e rede desconhecida não entram.
    const social = ((await call('post', `/admin/customers/${id}/socials`).send({ network: 'instagram', handle: '@Maria.Silva' }).expect(201)).body as Json).id as string;
    await call('put', `/admin/customers/${id}/socials/${social}`).send({ network: 'tiktok', handle: 'maria' }).expect(200);
    const socials = async () => ((await call('get', `/admin/customers/${id}/contacts`).expect(200)).body as Json).socials;
    expect(await socials()).toEqual([{ id: social, network: 'tiktok', handle: 'maria' }]);
    expect(codeOf(await call('post', `/admin/customers/${id}/socials`).send({ network: 'tiktok', handle: 'MARIA' }).expect(422))).toBe('FA436');
    expect(codeOf(await call('post', `/admin/customers/${id}/socials`).send({ network: 'orkut', handle: 'x' }).expect(422))).toBe('FA436');
    expect(codeOf(await call('post', `/admin/customers/${id}/socials`).send({ network: 'other', handle: ' ' }).expect(422))).toBe('FA436');
    await call('delete', `/admin/customers/${id}/socials/${social}`).expect(200);
    expect(await socials()).toEqual([]);

    // Forma de pagamento padrão: a ficha traz as formas; sem o campo no pedido, fica como está.
    const pix = (detail.payment_forms as Json[]).find((form) => form.name.toLowerCase() === 'pix')!.id as string;
    const save = (data: Json) =>
      call('patch', `/admin/customers/${id}`).send({ personType: 'individual', document: detail.document, name: 'Outro Nome', ...data }).expect(200);
    const preferred = async () => ((await call('get', `/admin/customers/${id}`).expect(200)).body as Json).default_payment_form_id;
    await save({ defaultPaymentFormId: pix });
    expect(await preferred()).toBe(pix);
    await save({});
    expect(await preferred()).toBe(pix);
    await save({ defaultPaymentFormId: '' });
    expect(await preferred()).toBeNull();

    // Tipo desconhecido, telefone inválido, sem permissão e id que não existe.
    expect(codeOf(await call('post', `/admin/customers/${id}/addresses`).send({ label: 'praia', street: 'X', city: 'Y', state: 'PR' }).expect(422))).toBe('FA676');
    expect(codeOf(await call('post', `/admin/customers/${id}/phones`).send({ number: '12' }).expect(422))).toBe('FA677');
    expect(codeOf(await call('post', `/admin/customers/${id}/phones`).send({ number: '41999990000' }).expect(409))).toBe('FA679');
    expect(codeOf(await call('post', `/admin/customers/${id}/addresses`, OPERATOR).send({ street: 'X', city: 'Y', state: 'PR' }).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/admin/customers/019a0000-0000-7000-8000-00000000ffff/contacts').expect(404))).toBe('FA006');
  });

  it('CEP: a base responde sem perguntar fora; o que ela não tem vem do ViaCEP e fica guardado', async () => {
    const code = cep();
    answer = () => json({ cep: `${code.slice(0, 5)}-${code.slice(5)}`, logradouro: 'Rua do Teste', bairro: 'Centro', localidade: 'Curitiba', uf: 'PR', ibge: '4106902' });
    const before = asked.length;
    expect((await call('get', `/admin/postal-codes/${code}`).expect(200)).body).toEqual({
      postal_code: code, street: 'Rua do Teste', district: 'Centro', city: 'Curitiba', city_code: '4106902', state: 'PR',
    });
    expect(asked.slice(before)).toEqual([`https://viacep.test/ws/${code}/json/`]);
    // Da segunda vez, só a base.
    await call('get', `/admin/postal-codes/${code}`).expect(200);
    expect(asked.length).toBe(before + 1);

    answer = () => json({ erro: true });
    expect(codeOf(await call('get', `/admin/postal-codes/${cep()}`).expect(404))).toBe('FA680');
    expect(codeOf(await call('get', '/admin/postal-codes/123').expect(404))).toBe('FA680');
    answer = () => new Response('', { status: 500 });
    expect(codeOf(await call('get', `/admin/postal-codes/${cep()}`).expect(503))).toBe('FA681');
    answer = () => Promise.reject(new TypeError('fetch failed'));
    expect(codeOf(await call('get', `/admin/postal-codes/${cep()}`).expect(503))).toBe('FA681');
    // O CEP não vai para o log.
    expect(logLines.join('')).not.toContain(code);
  });

  it('rua pelo nome: base primeiro; sem nada, pergunta ao ViaCEP com a UF e a cidade', async () => {
    const code = cep();
    const street = `Rua Inexistente ${randomInt(1e6)}`;
    answer = (url) => json(url.includes('/PR/Curitiba/') ? [
      { cep: code, logradouro: street, bairro: 'Bacacheri', localidade: 'Curitiba', uf: 'PR', ibge: '4106902' },
      { cep: 'quebrado', localidade: 'Curitiba', uf: 'PR' },
    ] : []);
    const query = (q: string) => `/admin/postal-codes?state=PR&city=Curitiba&cityCode=4106902&q=${encodeURIComponent(q)}`;
    const before = asked.length;
    const found = (await call('get', query(street)).expect(200)).body as Json[];
    expect(found).toEqual([expect.objectContaining({ postal_code: code, street, district: 'Bacacheri' })]);
    expect(asked.slice(before)).toEqual([`https://viacep.test/ws/PR/Curitiba/${encodeURIComponent(street)}/json/`]);
    // Agora a base já tem.
    await call('get', query(street)).expect(200);
    expect(asked.length).toBe(before + 1);
    // Menos de 3 letras: nem procura.
    expect((await call('get', query('ru')).expect(200)).body).toEqual([]);
    expect(asked.length).toBe(before + 1);
    // Parâmetros inválidos.
    expect(codeOf(await call('get', '/admin/postal-codes?state=XXX&city=Curitiba&cityCode=4106902&q=rua').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/postal-codes?state=PR&city=Curitiba&cityCode=41&q=rua').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', `/admin/postal-codes?state=PR&city=${encodeURIComponent('a/b')}&cityCode=4106902&q=rua`).expect(422))).toBe('FA005');
  });
});
