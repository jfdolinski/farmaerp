// Despesas contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomBytes, randomInt } from 'node:crypto';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { ExpenseScheduleService } from './../src/finance/expense-schedule.service.js';
import { testCnpj } from './nfe-fixture.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';
const OPERATOR = 'operador@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const SUL = '019a0000-0000-7000-8000-000000000006';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('despesas contra o banco real', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  let options: Json;
  let supplier: string;
  let today: string;
  let month: string;

  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const call = (method: 'get' | 'post' | 'patch', path: string, email = ADMIN) =>
    request(app.getHttpServer())
      [method](path)
      .set('X-Forwarded-For', newIp())
      .set('Authorization', `Bearer ${sessions.get(email)}`);
  const codeOf = (response: request.Response) => (response.body as Json).code as string;
  const typeId = (name: string) => (options.types as Json[]).find((t) => t.name === name.toUpperCase())!.id as string;
  const dayOffset = (n: number) => {
    const date = new Date(`${today}T12:00:00Z`);
    date.setUTCDate(date.getUTCDate() + n);
    return date.toISOString().slice(0, 10);
  };
  const expense = (changes: Json = {}) => ({
    branch: CENTRO, type: typeId('Energia'), supplier, description: 'Conta de luz', document: 'FAT-1', competence: month, amount: '450.00',
    installments: [{ dueDate: dayOffset(7), amount: '450.00' }], ...changes,
  });
  const monthOf = (n: number) => dayOffset(n).slice(0, 7);
  // A lista é pelo mês do vencimento: sem outro, o da despesa padrão (daqui a 7 dias).
  const list = async (query = '', due = monthOf(7)) => (await call('get', `/admin/expenses?month=${due}${query}`).expect(200)).body as Json;

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, MANAGER, OPERATOR]) {
      const response = await request(app.getHttpServer())
        .post('/auth/login')
        .set('X-Forwarded-For', newIp())
        .send({ email, password: PASSWORD })
        .expect(200);
      sessions.set(email, (response.body as Json).token as string);
    }
    supplier = ((await call('post', '/admin/suppliers').send({ cnpj: testCnpj(), legalName: 'Companhia de Energia Integração S.A.' }).expect(201)).body as Json).id as string;
    options = (await call('get', '/admin/expenses/options').expect(200)).body as Json;
    today = options.today as string;
    month = today.slice(0, 7);
  });

  afterAll(async () => {
    await app.close();
  });

  it('sem sessão, responde 401', async () => {
    const server = app.getHttpServer();
    await request(server).get('/admin/expenses').set('X-Forwarded-For', newIp()).expect(401);
    await request(server).get('/admin/expenses/options').set('X-Forwarded-For', newIp()).expect(401);
    await request(server).post('/admin/expenses').set('X-Forwarded-For', newIp()).send({}).expect(401);
    await request(server).post('/admin/expense-types').set('X-Forwarded-For', newIp()).send({ name: 'X' }).expect(401);
  });

  it('opções: tipos iniciais, filiais, fornecedores e o que cada um pode', async () => {
    expect((options.types as Json[]).map((t) => t.name)).toEqual(expect.arrayContaining(['ALUGUEL', 'ENERGIA', 'OUTRAS']));
    expect((options.suppliers as Json[]).map((s) => s.id)).toContain(supplier);
    expect(options.can_configure).toBe(true);
    expect((options.branches as Json[]).find((b) => b.id === CENTRO)).toMatchObject({ can_manage: true, can_pay: true, can_view: true });
    // O Gerente da Loja Centro lança e configura, mas não dá baixa.
    const manager = (await call('get', '/admin/expenses/options', MANAGER).expect(200)).body as Json;
    expect(manager.can_configure).toBe(true);
    expect((manager.branches as Json[]).find((b) => b.id === CENTRO)).toMatchObject({ can_manage: true, can_pay: false });
    expect(codeOf(await call('get', '/admin/expenses/options', OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/admin/expenses', OPERATOR).expect(403))).toBe('FA002');
  });

  it('tipos de despesa: cria, altera, recusa nome repetido e quem não configura', async () => {
    const name = `Seguro ${randomBytes(3).toString('hex')}`;
    const id = ((await call('post', '/admin/expense-types').send({ name }).expect(201)).body as Json).id as string;
    expect(codeOf(await call('post', '/admin/expense-types').send({ name: name.toUpperCase() }).expect(409))).toBe('FA270');
    expect(codeOf(await call('post', '/admin/expense-types').send({ name: '' }).expect(422))).toBe('FA271');
    expect(codeOf(await call('post', '/admin/expense-types').send({ name: 1 }).expect(422))).toBe('FA271');
    expect(codeOf(await call('post', `/admin/expense-types/${id}`).send({ name, isActive: 'x' }).expect(422))).toBe('FA271');
    await call('post', `/admin/expense-types/${id}`).send({ name: `${name} da loja`, isActive: false }).expect(200);
    const types = ((await call('get', '/admin/expenses/options').expect(200)).body as Json).types as Json[];
    expect(types.find((t) => t.id === id)).toMatchObject({ name: `${name} da loja`.toUpperCase(), is_active: false });
    expect(codeOf(await call('post', '/admin/expenses').send(expense({ type: id })).expect(422))).toBe('FA265');
    expect(codeOf(await call('post', '/admin/expense-types', OPERATOR).send({ name: 'Novo' }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', '/admin/expense-types/abc').send({ name: 'Novo' }).expect(422))).toBe('FA005');
  });

  it('implantação de filiais: exige o tipo, mostra a falta, dispensa e desfaz', async () => {
    const path = '/admin/branch-onboarding';
    const name = `Alarme ${randomBytes(3).toString('hex')}`;
    const type = ((await call('post', '/admin/expense-types').send({ name, isRequired: true }).expect(201)).body as Json).id as string;
    const item = async (email = ADMIN) => {
      const { branches } = (await call('get', path, email).expect(200)).body as { branches: { id: string; expenses: Json[] }[] };
      return branches.find((b) => b.id === CENTRO)!.expenses.find((e) => e.type_id === type);
    };
    const exempt = (reason: unknown, email = ADMIN) =>
      request(app.getHttpServer()).put(`${path}/expense-exemptions`).set('X-Forwarded-For', newIp())
        .set('Authorization', `Bearer ${sessions.get(email)}`).send({ branch: CENTRO, type, reason });
    await request(app.getHttpServer()).get(path).set('X-Forwarded-For', newIp()).expect(401);
    expect(codeOf(await call('get', path, OPERATOR).expect(403))).toBe('FA002');
    expect(await item(MANAGER)).toMatchObject({ status: 'missing', cause: 'never' });
    expect(codeOf(await exempt(undefined).expect(422))).toBe('FA302');
    expect(codeOf(await exempt('').expect(422))).toBe('FA302');
    expect(codeOf(await exempt('Sem alarme', OPERATOR).expect(403))).toBe('FA002');
    await exempt('Sem alarme', MANAGER).expect(200);
    expect(await item()).toMatchObject({ status: 'exempt' });
    await exempt(null).expect(200);
    expect(await item()).toMatchObject({ status: 'missing' });
    const schedule = { type, branch: CENTRO, supplier, dueDay: 10, amount: '90.00', amountKind: 'fixed', startsOn: month };
    await call('post', '/admin/expense-schedules').send(schedule).expect(201);
    expect(await item()).toMatchObject({ status: 'current' });
    expect(codeOf(await exempt('Sem alarme').expect(409))).toBe('FA397');
    // Sem a marca, o tipo deixa de ser exigido; os outros testes não veem esta despesa.
    expect(codeOf(await call('post', `/admin/expense-types/${type}`).send({ name, isRequired: 'x' }).expect(422))).toBe('FA271');
    await call('post', `/admin/expense-types/${type}`).send({ name, isActive: false, isRequired: false }).expect(200);
    expect(await item()).toBeUndefined();
  });

  it('lança com parcelas e rateio, aparece no contas a pagar, recebe baixa e não cancela paga', async () => {
    const id = ((await call('post', '/admin/expenses', MANAGER).send(expense({
      amount: 900, installments: [{ dueDate: dayOffset(-2), amount: 300, number: 'P1' }, { dueDate: dayOffset(28), amount: 600 }],
      allocations: [{ branch: CENTRO, percent: '60' }, { branch: SUL, percent: 40 }],
    })).expect(201)).body as Json).id as string;
    const result = await list(`&type=${typeId('Energia')}`, monthOf(-2));
    const row = (result.rows as Json[]).find((r) => r.id === id)!;
    expect(row).toMatchObject({ branch_id: CENTRO, type_name: 'ENERGIA', amount: 900, month_due_date: dayOffset(-2), paid: 0, balance: 900, status: 'open', overdue: true, document_number: 'FAT-1' });
    expect((row.titles as Json[]).map((t) => [t.line, t.number, t.amount])).toEqual([[1, 'P1', 300], [2, 'FAT-1', 600]]);
    expect(Object.fromEntries((row.allocations as Json[]).map((x) => [x.branch_id, x.amount]))).toEqual({ [CENTRO]: 540, [SUL]: 360 });
    expect((result.by_type as Json[]).find((t) => t.name === 'ENERGIA')!.amount).toBeGreaterThanOrEqual(300);
    expect((result.by_branch as Json[]).find((b) => b.branch_id === SUL)!.amount).toBeGreaterThanOrEqual(120);
    // Filtro pela filial do rateio.
    expect(((await list(`&branch=${SUL}`, monthOf(-2))).rows as Json[]).map((r) => r.id)).toContain(id);

    // No contas a pagar, com a origem; a baixa é a de sempre.
    const first = (row.titles as Json[])[0].id as string;
    const payables = ((await call('get', `/admin/payables?supplier=${supplier}`).expect(200)).body as Json).rows as Json[];
    expect(payables.find((p) => p.id === first)).toMatchObject({ expense_id: id, expense_type: 'ENERGIA', invoice_id: null, amount: 300 });
    expect(codeOf(await call('post', `/admin/payables/${first}/payments`, MANAGER).send({ paidOn: today, principal: 300, method: 'pix' }).expect(403))).toBe('FA002');
    const payment = ((await call('post', `/admin/payables/${first}/payments`).send({ paidOn: today, principal: 300, method: 'pix' }).expect(201)).body as Json).id as string;
    expect(((await list('', monthOf(-2))).rows as Json[]).find((r) => r.id === id)).toMatchObject({ status: 'partial', paid: 300, balance: 600 });

    expect(codeOf(await call('post', `/admin/expenses/${id}/cancel`).send({ reason: 'Lançada em duplicidade' }).expect(409))).toBe('FA268');
    await call('post', `/admin/payables/payments/${payment}/reverse`).send({ reason: 'Baixa por engano' }).expect(200);
    expect(codeOf(await call('post', `/admin/expenses/${id}/cancel`).send({ reason: '' }).expect(422))).toBe('FA302');
    await call('post', `/admin/expenses/${id}/cancel`, MANAGER).send({ reason: 'Lançada em duplicidade' }).expect(200);
    expect(codeOf(await call('post', `/admin/expenses/${id}/cancel`).send({ reason: 'Outra vez, sem querer' }).expect(409))).toBe('FA269');
    expect(((await list('', monthOf(-2))).rows as Json[]).map((r) => r.id)).not.toContain(id);
    expect(((await list('&status=cancelled', monthOf(-2))).rows as Json[]).find((r) => r.id === id)).toMatchObject({ status: 'cancelled', cancel_reason: 'LANÇADA EM DUPLICIDADE' });
    const after = ((await call('get', `/admin/payables?supplier=${supplier}&status=all`).expect(200)).body as Json).rows as Json[];
    expect(after.map((p) => p.id)).not.toContain(first);
  });

  it('sem competência, vale o mês do primeiro vencimento; mês torto é recusado', async () => {
    const id = ((await call('post', '/admin/expenses').send(expense({ competence: null })).expect(201)).body as Json).id as string;
    expect(((await list()).rows as Json[]).find((r) => r.id === id)).toMatchObject({ competence: `${monthOf(7)}-01`, month_amount: 450, month_status: 'open' });
    expect(codeOf(await call('post', '/admin/expenses').send(expense({ competence: '12/2026' })).expect(422))).toBe('FA265');
  });

  it('código de barras: lê, lança com a parcela, avisa o repetido e recusa o que não confere', async () => {
    // Boleto montado aqui, com o campo livre sorteado: o banco de testes é reaproveitado.
    const rest11 = (digits: string) => [...digits].reverse().reduce((sum, c, i) => sum + Number(c) * (2 + (i % 8)), 0) % 11;
    const factor = 1000 + Math.round((Date.parse(`${dayOffset(7)}T00:00:00Z`) - Date.UTC(2025, 1, 22)) / 86_400_000);
    const free = BigInt(`0x${randomBytes(9).toString('hex')}`).toString().padStart(25, '0').slice(-25);
    const tail = `${factor}0000045000${free}`;
    const rest = rest11(`3419${tail}`);
    const barcode = `3419${rest < 2 || rest === 10 ? 1 : 11 - rest}${tail}`;
    const read = (code: unknown, email = ADMIN) => call('post', '/admin/payables/code', email).send({ code });

    const found = (await read(barcode).expect(200)).body as Json;
    expect(found).toMatchObject({ barcode, kind: 'boleto', bank: '341', amount: 450, due_date: dayOffset(7), used_by: null });
    // A linha digitável lê o mesmo boleto.
    expect(((await read(found.line).expect(200)).body as Json).barcode).toBe(barcode);
    const installments = [{ dueDate: dayOffset(7), amount: '450.00', barcode: found.line }];
    await call('post', '/admin/expenses', MANAGER).send(expense({ installments })).expect(201);
    expect(((await read(barcode).expect(200)).body as Json).used_by).toMatchObject({ amount: 450, due_date: dayOffset(7), status: 'open' });
    expect(codeOf(await call('post', '/admin/expenses').send(expense({ installments })).expect(409))).toBe('FA444');
    expect(codeOf(await call('post', '/admin/expenses').send(expense({ installments: [{ ...installments[0], barcode: '123' }] })).expect(422))).toBe('FA443');
    for (const bad of ['', null, 123, '1'.repeat(47), '1'.repeat(300)]) expect(codeOf(await read(bad).expect(422))).toBe('FA443');
    expect(codeOf(await read(barcode, OPERATOR).expect(403))).toBe('FA002');

    // No título já lançado: a lista traz a linha digitável, e a edição troca, recusa o repetido e tira.
    const other = ((await call('post', '/admin/expenses').send(expense()).expect(201)).body as Json).id as string;
    const payables = async () => ((await call('get', '/admin/payables?status=all').expect(200)).body as Json).rows as Json[];
    const used = (await payables()).find((row) => row.barcode === found.line)!;
    const empty = (await payables()).find((row) => row.expense_id === other)!;
    expect(empty.barcode).toBeNull();
    expect(codeOf(await call('patch', `/admin/payables/${empty.id as string}`).send({ barcode }).expect(409))).toBe('FA444');
    expect(codeOf(await call('patch', `/admin/payables/${empty.id as string}`).send({ barcode: '123' }).expect(422))).toBe('FA443');
    await call('patch', `/admin/payables/${used.id as string}`).send({ barcode: null }).expect(200);
    expect((await call('patch', `/admin/payables/${empty.id as string}`).send({ barcode }).expect(200)).body).toMatchObject({ barcode: found.line });
    await request(app.getHttpServer()).post('/admin/payables/code').set('X-Forwarded-For', newIp()).send({ code: barcode }).expect(401);
  });

  it('nasce paga para quem dá baixa; o Gerente não lança paga', async () => {
    const paid = { paidOn: today, method: 'cash' };
    expect(codeOf(await call('post', '/admin/expenses', MANAGER).send(expense({ paid })).expect(403))).toBe('FA002');
    const id = ((await call('post', '/admin/expenses').send(expense({ paid })).expect(201)).body as Json).id as string;
    expect(((await list('&status=paid')).rows as Json[]).find((r) => r.id === id)).toMatchObject({ status: 'paid', paid: 450, balance: 0 });
    expect(codeOf(await call('post', '/admin/expenses').send(expense({ paid: { paidOn: dayOffset(2), method: 'cash' } })).expect(422))).toBe('FA659');
    expect(codeOf(await call('post', '/admin/expenses').send(expense({ paid: { paidOn: 'ontem', method: 'cash' } })).expect(422))).toBe('FA659');
  });

  it('parcelas com desconto, acréscimo e taxa de boleto; o ajuste no contas a pagar até a baixa', async () => {
    const id = ((await call('post', '/admin/expenses', MANAGER).send(expense({
      installments: [{ dueDate: dayOffset(7), amount: '450.00', discount: '10.00', bankFee: 2.5 }],
    })).expect(201)).body as Json).id as string;
    const row = ((await list()).rows as Json[]).find((r) => r.id === id)!;
    expect(row).toMatchObject({ amount: 450, amount_due: 442.5, balance: 442.5 });
    const title = (row.titles as Json[])[0].id as string;
    expect(codeOf(await call('post', '/admin/expenses').send(expense({ installments: [{ dueDate: dayOffset(7), amount: '450.00', surcharge: '1,50' }] })).expect(422))).toBe('FA343');

    // O Gerente lança despesas e ajusta o título; o operador não.
    expect(codeOf(await call('post', `/admin/payables/${title}/adjustments`, OPERATOR).send({ bankFee: 3 }).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', `/admin/payables/${title}/adjustments`).send({ discount: 'x' }).expect(422))).toBe('FA343');
    expect(codeOf(await call('post', `/admin/payables/${title}/adjustments`).send({ discount: 450 }).expect(422))).toBe('FA343');
    expect(await call('post', `/admin/payables/${title}/adjustments`, MANAGER).send({ surcharge: '4.00', bankFee: 3, reason: 'Boleto novo' }).expect(200).then((r) => r.body))
      .toEqual({ discount: 0, surcharge: 4, bank_fee: 3, amount_due: 457 });
    const listed = (((await call('get', `/admin/payables?supplier=${supplier}`).expect(200)).body as Json).rows as Json[]).find((p) => p.id === title)!;
    expect(listed).toMatchObject({ amount: 450, amount_due: 457, balance: 457, surcharge: 4, bank_fee: 3, can_adjust: true });
    expect((listed.adjustments as Json[]).map((h) => [h.previous_discount, h.discount, h.surcharge, h.bank_fee, h.reason])).toEqual([[10, 0, 4, 3, 'BOLETO NOVO']]);

    await call('post', `/admin/payables/${title}/payments`).send({ paidOn: today, principal: 457, method: 'boleto' }).expect(201);
    expect(((await list('&status=paid')).rows as Json[]).find((r) => r.id === id)).toMatchObject({ status: 'paid', paid: 457, balance: 0 });
    expect(codeOf(await call('post', `/admin/payables/${title}/adjustments`).send({ bankFee: 1 }).expect(409))).toBe('FA344');
  });

  it('programação: cria, a rotina gera a despesa do mês uma vez e o valor é confirmado', async () => {
    const description = `Link da loja ${randomBytes(3).toString('hex')}`;
    const schedule = (changes: Json = {}) => ({
      type: typeId('Internet e telefone'), branch: CENTRO, supplier, description, dueDay: 28, amount: '199.90', amountKind: 'variable',
      allocations: [], startsOn: month, endsOn: null, ...changes,
    });
    const saved = (await call('post', '/admin/expense-schedules', MANAGER).send(schedule()).expect(201)).body as Json;
    const id = saved.id as string;
    // Salvar já lança a despesa do mês (e a do seguinte, com vencimento a até 35 dias).
    expect((saved.dueDates as string[])[0]).toBe(`${month}-28`);
    const listed = ((await call('get', '/admin/expense-schedules').expect(200)).body as Json[]).find((s) => s.id === id)!;
    expect(listed).toMatchObject({ type_name: 'INTERNET E TELEFONE', branch_id: CENTRO, due_day: 28, amount: 199.9, amount_kind: 'variable', starts_on: month, ends_on: null, is_active: true });

    await app.get(ExpenseScheduleService).tick();
    await app.get(ExpenseScheduleService).tick();
    const mine = async () => ((await list(`&type=${typeId('Internet e telefone')}`, month)).rows as Json[]).filter((r) => r.description === description.toUpperCase() && r.scheduled && r.competence === `${month}-01`);
    // A despesa do mês é gerada uma vez só, mesmo com a rotina rodando de novo.
    const rows = await mine();
    expect(rows).toHaveLength(1);
    expect(rows[0]).toMatchObject({ amount: 199.9, amount_pending: true, can_adjust: true, status: 'open', created_by_name: null });
    const expenseId = rows[0].id as string;

    expect(codeOf(await call('post', `/admin/expenses/${expenseId}/amount`).send({ amount: 'x' }).expect(422))).toBe('FA265');
    expect(codeOf(await call('post', `/admin/expenses/${expenseId}/amount`).send({ amount: 210, dueDate: '28/12' }).expect(422))).toBe('FA265');
    expect(codeOf(await call('post', `/admin/expenses/${expenseId}/amount`, OPERATOR).send({ amount: 210 }).expect(403))).toBe('FA002');
    await call('post', `/admin/expenses/${expenseId}/amount`, MANAGER).send({ amount: '213.47' }).expect(200);
    expect((await mine())[0]).toMatchObject({ amount: 213.47, balance: 213.47, amount_pending: false });
    const titles = ((await call('get', `/admin/payables?supplier=${supplier}`).expect(200)).body as Json).rows as Json[];
    expect(titles.find((p) => p.expense_id === expenseId)).toMatchObject({ amount: 213.47, expense_amount_pending: false });

    // Desativada, não gera mais; a alteração e as recusas.
    await call('post', `/admin/expense-schedules/${id}`).send(schedule({ isActive: false, amountKind: 'fixed' })).expect(200);
    await call('post', `/admin/expenses/${expenseId}/cancel`).send({ reason: 'Contrato encerrado' }).expect(200);
    expect(codeOf(await call('post', `/admin/expenses/${expenseId}/amount`).send({ amount: 10 }).expect(409))).toBe('FA273');
    for (const changes of [{ dueDay: 0 }, { dueDay: '10' }, { amount: 'x' }, { amountKind: 'talvez' }, { startsOn: '2026' }, { endsOn: '2000-01' }, { isActive: 'sim' }] as Json[]) {
      expect(codeOf(await call('post', '/admin/expense-schedules').send(schedule(changes)).expect(422))).toBe('FA272');
    }
    expect(codeOf(await call('post', '/admin/expense-schedules').send(schedule({ allocations: [{ branch: CENTRO, percent: 10 }] })).expect(422))).toBe('FA266');
    expect(codeOf(await call('post', '/admin/expense-schedules', MANAGER).send(schedule({ branch: SUL })).expect(403))).toBe('FA002');
    expect(codeOf(await call('post', '/admin/expense-schedules', OPERATOR).send(schedule()).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/admin/expense-schedules', OPERATOR).expect(403))).toBe('FA002');
    await request(app.getHttpServer()).get('/admin/expense-schedules').set('X-Forwarded-For', newIp()).expect(401);
  });

  it('impostos: no lançamento, na correção e nos créditos tributários', async () => {
    const taxes = [{ kind: 'pis', base: '450.00', rate: '1.65', amount: '7.43', creditable: true }, { kind: 'icms', base: 450, rate: 18, amount: 81 }];
    const id = ((await call('post', '/admin/expenses', MANAGER).send(expense({ taxes })).expect(201)).body as Json).id as string;
    const row = async () => ((await list()).rows as Json[]).find((r) => r.id === id)!;
    expect((await row()).taxes).toEqual([
      { kind: 'icms', base: 450, rate: 18, amount: 81, creditable: false, source: 'manual' },
      { kind: 'pis', base: 450, rate: 1.65, amount: 7.43, creditable: true, source: 'manual' },
    ]);
    await call('post', `/admin/expenses/${id}/taxes`, MANAGER).send({ taxes: [{ kind: 'cbs', amount: 4.05, creditable: true }, { kind: 'irrf', amount: '6.75' }] }).expect(200);
    expect(((await row()).taxes as Json[]).map((x) => [x.kind, x.amount, x.creditable])).toEqual([['cbs', 4.05, true], ['irrf', 6.75, false]]);

    const credits = (await call('get', `/admin/expenses/tax-credits?from=${month}&to=${month}&branch=${CENTRO}`).expect(200)).body as Json;
    expect(credits).toMatchObject({ from: month, to: month });
    expect((credits.rows as Json[]).find((r) => r.expense_id === id && r.kind === 'cbs')).toMatchObject({ amount: 4.05, creditable: true, type_name: 'ENERGIA', month });
    expect((credits.totals as Json[]).find((x) => x.kind === 'cbs')!.credit).toBeGreaterThanOrEqual(4.05);
    expect((credits.totals as Json[]).find((x) => x.kind === 'irrf')).toMatchObject({ credit: 0 });

    // Imposto inválido desfaz o lançamento inteiro.
    const before = ((await list()).rows as Json[]).length;
    expect(codeOf(await call('post', '/admin/expenses').send(expense({ taxes: [{ kind: 'pis', amount: 9999 }] })).expect(422))).toBe('FA274');
    expect(((await list()).rows as Json[]).length).toBe(before);
    for (const bad of [[{ kind: 'iptu', amount: 1 }], [{ kind: 'pis' }], [{ kind: 'pis', amount: '1,00' }], [{ kind: 'iss', amount: 1, creditable: 'sim' }], 'pis'] as unknown[]) {
      expect(codeOf(await call('post', `/admin/expenses/${id}/taxes`).send({ taxes: bad }).expect(422))).toBe('FA274');
    }
    expect(codeOf(await call('post', `/admin/expenses/${id}/taxes`).send({ taxes: [{ kind: 'iss', amount: 1, creditable: true }] }).expect(422))).toBe('FA274');
    expect(codeOf(await call('post', `/admin/expenses/${id}/taxes`, OPERATOR).send({ taxes: [] }).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/admin/expenses/tax-credits', OPERATOR).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/admin/expenses/tax-credits?from=2026').expect(422))).toBe('FA005');
    await request(app.getHttpServer()).get('/admin/expenses/tax-credits').set('X-Forwarded-For', newIp()).expect(401);
  });

  it('contas a pagar em planilha: edição na linha, filtros, somas e baixa de vários', async () => {
    const make = async (amount: string, days: number) => {
      const id = ((await call('post', '/admin/expenses').send(expense({ amount, installments: [{ dueDate: dayOffset(days), amount }] })).expect(201)).body as Json).id as string;
      return ((((await list('', monthOf(days))).rows as Json[]).find((r) => r.id === id)!.titles as Json[])[0].id) as string;
    };
    const [first, second] = [await make('120.00', 3), await make('80.00', 4)];
    const payables = async (query: string) => (await call('get', `/admin/payables?${query}`).expect(200)).body as Json;
    const rowOf = async (id: string) => ((await payables(`status=all&suppliers=${supplier}`)).rows as Json[]).find((r) => r.id === id) as Json;

    // Edição na linha: só o administrador tem a permissão nova.
    expect(await rowOf(first)).toMatchObject({ can_edit: true, amount: 120 });
    expect(codeOf(await call('patch', `/admin/payables/${first}`, MANAGER).send({ dueDate: dayOffset(9) }).expect(403))).toBe('FA002');
    expect((await call('patch', `/admin/payables/${first}`).send({ dueDate: dayOffset(9), number: 'bol 9', discount: '5.00' }).expect(200)).body)
      .toMatchObject({ due_date: dayOffset(9), number: 'BOL 9', discount: 5, amount_due: 115 });
    expect(await rowOf(first)).toMatchObject({ due_date: dayOffset(9), number: 'BOL 9', balance: 115 });
    expect(((await rowOf(first)).edits as Json[])).toHaveLength(1);
    // O valor do título de despesa muda na despesa.
    expect(codeOf(await call('patch', `/admin/payables/${first}`).send({ amount: 100, reason: 'Conta veio menor' }).expect(409))).toBe('FA360');
    for (const body of [{}, { reason: 'só o motivo' }, { dueDate: '09/01/2027' }, { amount: '1,5' }, { number: 9 }, { discount: 'x' }]) {
      expect(codeOf(await call('patch', `/admin/payables/${first}`).send(body).expect(422))).toBe('FA361');
    }

    // Filtros: vários fornecedores, origem e tipo de despesa; as somas seguem os filtros.
    const filtered = await payables(`suppliers=${supplier}&origin=expense`);
    expect((filtered.rows as Json[]).map((r) => r.id)).toEqual(expect.arrayContaining([first, second]));
    expect(filtered.totals.open.amount).toBeGreaterThanOrEqual(195);
    expect((filtered.suppliers as Json[]).some((s) => s.id === supplier)).toBe(true);
    expect(((await payables(`suppliers=${supplier}&origin=invoice`)).rows as Json[]).map((r) => r.id)).not.toContain(first);
    const typeOf = (await rowOf(first)).expense_type_id as string;
    expect(((await payables(`expenseTypes=${typeOf}&status=all`)).rows as Json[]).map((r) => r.id)).toContain(first);
    expect(codeOf(await call('get', '/admin/payables?origin=outra').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/payables?suppliers=abc').expect(422))).toBe('FA005');

    // Exclusão: pede títulos e motivo; título de despesa não sai por aqui (cancela-se a despesa).
    expect(codeOf(await call('post', '/admin/payables/delete').send({ ids: [], reason: 'Lançado em dobro' }).expect(422))).toBe('FA361');
    expect(codeOf(await call('post', '/admin/payables/delete').send({ ids: [first], reason: 'abc' }).expect(422))).toBe('FA382');
    expect((await call('post', '/admin/payables/delete').send({ ids: [first], reason: 'Lançado em dobro' }).expect(200)).body)
      .toEqual({ deleted: 0, total: 0, failed: [{ id: first, code: 'FA381' }] });
    expect(await rowOf(first)).toMatchObject({ status: 'open', can_delete: false });

    // Mescla e divisão: título de despesa não se mescla; a divisão soma o valor e fica na mesma despesa.
    for (const body of [{}, { ids: [first] }, { ids: [first, second], dueDate: '09/01/2027' }, { ids: [first, second], number: 9 }]) {
      expect(codeOf(await call('post', '/admin/payables/merge').send(body).expect(422))).toBe('FA361');
    }
    expect(codeOf(await call('post', '/admin/payables/merge').send({ ids: [first, second] }).expect(409))).toBe('FA384');
    expect(codeOf(await call('post', `/admin/payables/${first}/unmerge`).expect(422))).toBe('FA361');
    const third = await make('90.00', 6);
    expect(await rowOf(third)).toMatchObject({ can_split: true, can_merge: false, can_unmerge: false, is_merge: false });
    for (const body of [{}, { parts: [{ amount: 90, dueDate: dayOffset(6) }] }, { parts: [{ amount: '4,5', dueDate: dayOffset(6) }, { amount: 45, dueDate: dayOffset(7) }] },
      { parts: [{ amount: 45 }, { amount: 45, dueDate: dayOffset(7) }] }]) {
      expect(codeOf(await call('post', `/admin/payables/${third}/split`).send(body).expect(422))).toBe('FA361');
    }
    const halves = (amount: number) => ({ parts: [{ amount, dueDate: dayOffset(6) }, { amount: '40.00', dueDate: dayOffset(36), number: 'parte 2' }] });
    expect(codeOf(await call('post', `/admin/payables/${third}/split`).send(halves(40)).expect(422))).toBe('FA388');
    expect(codeOf(await call('post', `/admin/payables/${third}/split`, MANAGER).send(halves(50)).expect(403))).toBe('FA002');
    const parts = ((await call('post', `/admin/payables/${third}/split`).send(halves(50)).expect(201)).body as Json).ids as string[];
    expect(parts).toHaveLength(2);
    expect(await rowOf(third)).toBeUndefined();
    expect(await rowOf(parts[1])).toMatchObject({ amount: 40, due_date: dayOffset(36), number: 'PARTE 2', split_from: { amount: 90 } });

    expect(codeOf(await call('post', '/admin/payables/payments').send({ ids: [], paidOn: today, method: 'pix' }).expect(422))).toBe('FA659');
    const missing = '019a0000-0000-7000-8000-00000000ffff';
    expect((await call('post', '/admin/payables/payments').send({ ids: [first, missing], paidOn: today, method: 'pix' }).expect(200)).body)
      .toEqual({ paid: 0, total: 0, failed: [{ id: missing, code: 'FA006' }] });
    expect(await rowOf(first)).toMatchObject({ status: 'open' });
    expect((await call('post', '/admin/payables/payments', MANAGER).send({ ids: [first], paidOn: today, method: 'pix' }).expect(200)).body)
      .toMatchObject({ paid: 0, failed: [{ id: first, code: 'FA002' }] });
    expect((await call('post', '/admin/payables/payments').send({ ids: [first, second], paidOn: today, method: 'transfer', note: 'Lote' }).expect(200)).body)
      .toEqual({ paid: 2, total: 195, failed: [] });
    expect(await rowOf(first)).toMatchObject({ status: 'paid', paid: 115 });
    expect(await rowOf(second)).toMatchObject({ status: 'paid', paid: 80 });
  });

  it('recusa dados inválidos e quem não pode', async () => {
    for (const changes of [
      { amount: 'abc' }, { amount: '10,00' }, { competence: '2026-1' }, { competence: 202601 }, { installments: 'uma' }, { installments: [] },
      { installments: [{ dueDate: '10/01/2026', amount: 450 }] }, { installments: [{ dueDate: dayOffset(1), amount: 'x' }] },
      { description: 'x'.repeat(201) }, { allocations: 'tudo' }, { allocations: [{ branch: 1, percent: 100 }] },
    ] as Json[]) {
      expect(codeOf(await call('post', '/admin/expenses').send(expense(changes)).expect(422))).toBe('FA265');
    }
    expect(codeOf(await call('post', '/admin/expenses').send(expense({ branch: 'abc' })).expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/expenses').send(expense({ installments: [{ dueDate: dayOffset(1), amount: 400 }] })).expect(422))).toBe('FA267');
    expect(codeOf(await call('post', '/admin/expenses').send(expense({ allocations: [{ branch: CENTRO, percent: 50 }] })).expect(422))).toBe('FA266');
    expect(codeOf(await call('post', '/admin/expenses').send(expense({ allocations: [{ branch: CENTRO, percent: 'x' }] })).expect(422))).toBe('FA266');
    expect(codeOf(await call('post', '/admin/expenses', OPERATOR).send(expense()).expect(403))).toBe('FA002');
    // O Gerente só tem o perfil na Loja Centro.
    expect(codeOf(await call('post', '/admin/expenses', MANAGER).send(expense({ branch: SUL })).expect(403))).toBe('FA002');
    expect(codeOf(await call('get', '/admin/expenses?month=2026-13').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/expenses?status=x').expect(422))).toBe('FA005');
    expect(codeOf(await call('get', '/admin/expenses?branch=abc').expect(422))).toBe('FA005');
    expect(codeOf(await call('post', '/admin/expenses/abc/cancel').send({ reason: 'Sem identificador' }).expect(422))).toBe('FA005');
  });
});
