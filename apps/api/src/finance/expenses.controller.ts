import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Query, Res, StreamableFile, UseGuards } from '@nestjs/common';
import type { Response } from 'express';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, paymentCode, requireUuid, type Body } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const DAY = /^\d{4}-\d{2}-\d{2}$/;
const MONTH = /^\d{4}-(0[1-9]|1[0-2])$/;
const STATUSES = new Set(['active', 'open', 'paid', 'cancelled', 'all']);

/** Valor com até 2 casas (número ou texto "12.34"). */
function decimal(value: unknown, code: 'FA265' | 'FA266'): number {
  const number = typeof value === 'number' ? value : typeof value === 'string' && /^\d{1,13}(\.\d{1,2})?$/.test(value) ? Number(value) : Number.NaN;
  if (!Number.isFinite(number)) throw new AppError(code);
  return number;
}
/** Texto opcional de até [max] caracteres; vazio vale ausente. */
function text(body: Body, field: string, max: number): string | null {
  const value = body[field];
  if (value === undefined || value === null) return null;
  if (typeof value !== 'string' || value.length > max) throw new AppError('FA265');
  return value.trim() || null;
}
function list(value: unknown, max: number): Body[] {
  if (!Array.isArray(value) || value.length > max) throw new AppError('FA265');
  return value.map((item) => {
    if (item === null || typeof item !== 'object' || Array.isArray(item)) throw new AppError('FA265');
    return item as Body;
  });
}

/** Desconto, acréscimo ou taxa de boleto da parcela: até 2 casas; ausente vale 0. */
function adjustment(value: unknown): number {
  if (value === undefined || value === null || value === '') return 0;
  const number = typeof value === 'number' ? value : typeof value === 'string' && /^\d{1,13}(\.\d{1,2})?$/.test(value) ? Number(value) : Number.NaN;
  if (!Number.isFinite(number)) throw new AppError('FA343');
  return number;
}

const TAX_KINDS = new Set(['pis', 'cofins', 'icms', 'ibs', 'cbs', 'iss', 'irrf', 'inss', 'csrf']);
/** Número com até [places] casas (número ou texto "12.34"); ausente vale null. */
function taxNumber(value: unknown, places: number): number | null {
  if (value === undefined || value === null || value === '') return null;
  const number = typeof value === 'number' ? value : typeof value === 'string' && new RegExp(`^\\d{1,13}(\\.\\d{1,${places}})?$`).test(value) ? Number(value) : Number.NaN;
  if (!Number.isFinite(number)) throw new AppError('FA274');
  return number;
}
/** Impostos informados: [{kind, base, rate, amount, creditable}]. */
function taxesOf(value: unknown): Body[] {
  if (!Array.isArray(value) || value.length > 9) throw new AppError('FA274');
  return value.map((raw) => {
    if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) throw new AppError('FA274');
    const item = raw as Body;
    const amount = taxNumber(item.amount, 2);
    if (typeof item.kind !== 'string' || !TAX_KINDS.has(item.kind) || amount === null) throw new AppError('FA274');
    if (item.creditable !== undefined && item.creditable !== null && typeof item.creditable !== 'boolean') throw new AppError('FA274');
    return { kind: item.kind, base: taxNumber(item.base, 2), rate: taxNumber(item.rate, 4), amount, creditable: item.creditable === true };
  });
}

/** Despesas: lista do mês com os resumos, lançamento e cancelamento. Regras e permissões no banco. */
@Controller('admin/expenses')
@UseGuards(SessionGuard)
export class ExpensesController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  list(
    @Query('month') month?: string,
    @Query('branch') branch?: string,
    @Query('type') type?: string,
    @Query('supplier') supplier?: string,
    @Query('status') status?: string,
  ) {
    if (month !== undefined && month !== '' && !MONTH.test(month)) throw new AppError('FA005');
    if (status !== undefined && status !== '' && !STATUSES.has(status)) throw new AppError('FA005');
    const filters = {
      month: month || undefined,
      branch: branch ? requireUuid(branch) : undefined,
      type: type ? requireUuid(type) : undefined,
      supplier: supplier ? requireUuid(supplier) : undefined,
      status: status || undefined,
    };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.expenses($1::jsonb) AS x', [JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Créditos tributários das despesas: from e to (aaaa-mm) e branch. */
  @Get('tax-credits')
  taxCredits(@Query('from') from?: string, @Query('to') to?: string, @Query('branch') branch?: string) {
    for (const value of [from, to]) if (value !== undefined && value !== '' && !MONTH.test(value)) throw new AppError('FA005');
    const filters = { from: from || undefined, to: to || undefined, branch: branch ? requireUuid(branch) : undefined };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.expense_tax_credits($1::jsonb) AS x', [JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Faturas recebidas por e-mail: status (pending ou all) e branch. Vem com as despesas que aceitam vínculo. */
  @Get('mails')
  mails(@Query('status') status?: string, @Query('branch') branch?: string) {
    if (status !== undefined && status !== '' && status !== 'pending' && status !== 'all') throw new AppError('FA005');
    const filters = { status: status || undefined, branch: branch ? requireUuid(branch) : undefined };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.expense_mails($1::jsonb) AS x', [JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Vincula a fatura sem despesa a uma despesa da mesma filial: expense. */
  @Post('mails/:id/link')
  @HttpCode(200)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  async linkMail(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const mailId = requireUuid(id);
    const expenseId = requireUuid(asBody(rawBody).expense);
    const outcome = await this.database.withContext(async (client) =>
      (await client.query<{ o: string }>('SELECT app.link_expense_mail($1, $2) AS o', [mailId, expenseId])).rows[0].o,
    );
    return { status: 'ok', outcome };
  }

  /** Marca o aviso da fatura como conferido. */
  @Post('mails/:id/resolve')
  @HttpCode(200)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  async resolveMail(@Param('id') id: string) {
    const mailId = requireUuid(id);
    await this.database.withContext((client) => client.query('SELECT app.resolve_expense_mail($1)', [mailId]));
    return { status: 'ok' };
  }

  /**
   * Um anexo de fatura recebida. PDF e imagem abrem na tela; o resto baixa. O conteúdo veio de fora:
   * sai sem poder rodar nada (sandbox) e sem o navegador adivinhar o tipo.
   */
  @Get('files/:id')
  async file(@Param('id') id: string, @Res({ passthrough: true }) res: Response) {
    const fileId = requireUuid(id);
    const row = await this.database.withContext(async (client) =>
      (await client.query<{ file_name: string; content_type: string; kind: string; content: Buffer }>(
        'SELECT * FROM app.expense_mail_file($1)', [fileId])).rows[0],
    );
    const inline = row.kind === 'pdf' || row.kind === 'image';
    const type = row.kind === 'pdf' ? 'application/pdf' : row.kind === 'image' && /^image\/(png|jpeg|webp)$/.test(row.content_type) ? row.content_type
      : row.kind === 'xml' ? 'application/xml' : 'application/octet-stream';
    res.setHeader('Content-Type', type);
    res.setHeader('Content-Disposition', `${inline && type !== 'application/octet-stream' ? 'inline' : 'attachment'}; filename*=UTF-8''${encodeURIComponent(row.file_name)}`);
    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('Content-Security-Policy', "sandbox; default-src 'none'");
    res.setHeader('Cache-Control', 'private, no-store');
    return new StreamableFile(row.content);
  }

  /** Tipos, filiais, fornecedores e o que a pessoa pode fazer. */
  @Get('options')
  options() {
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.expense_options() AS x')).rows[0].x,
    );
  }

  /**
   * Lança a despesa: branch, type, supplier, description, document, competence (aaaa-mm, opcional: o mês do primeiro vencimento), amount,
   * installments [{dueDate, amount, number, discount, surcharge, bankFee, barcode}], allocations [{branch, percent}], paid {paidOn, method} e
   * taxes [{kind, base, rate, amount, creditable}].
   */
  @Post()
  @HttpCode(201)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  async create(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const competence = body.competence === undefined || body.competence === null || body.competence === '' ? null : body.competence;
    if (competence !== null && (typeof competence !== 'string' || !MONTH.test(competence))) throw new AppError('FA265');
    const installments = list(body.installments, 120).map((item) => {
      if (typeof item.dueDate !== 'string' || !DAY.test(item.dueDate)) throw new AppError('FA265');
      return {
        dueDate: item.dueDate,
        amount: decimal(item.amount, 'FA265'),
        number: text(item, 'number', 60),
        discount: adjustment(item.discount),
        surcharge: adjustment(item.surcharge),
        bankFee: adjustment(item.bankFee),
        barcode: paymentCode(item.barcode),
      };
    });
    const allocations = body.allocations === undefined || body.allocations === null ? [] : list(body.allocations, 200).map((item) => {
      if (typeof item.branch !== 'string') throw new AppError('FA265');
      return { branch: requireUuid(item.branch), percent: decimal(item.percent, 'FA266') };
    });
    let paid: { paidOn: string; method: string } | null = null;
    if (body.paid !== undefined && body.paid !== null) {
      const raw = asBody(body.paid);
      if (typeof raw.paidOn !== 'string' || !DAY.test(raw.paidOn) || typeof raw.method !== 'string' || raw.method.length > 20) throw new AppError('FA659');
      paid = { paidOn: raw.paidOn, method: raw.method };
    }
    const data = {
      branch: requireUuid(body.branch),
      type: requireUuid(body.type),
      supplier: requireUuid(body.supplier),
      description: text(body, 'description', 200),
      document: text(body, 'document', 60),
      competence,
      amount: decimal(body.amount, 'FA265'),
      installments,
      allocations,
      paid,
    };
    const taxes = body.taxes === undefined || body.taxes === null ? [] : taxesOf(body.taxes);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>('SELECT app.create_expense($1::jsonb) AS id', [JSON.stringify(data)]);
      // Na mesma transação: imposto inválido desfaz o lançamento.
      if (taxes.length > 0) await client.query('SELECT app.set_expense_taxes($1, $2::jsonb)', [rows[0].id, JSON.stringify(taxes)]);
      return { id: rows[0].id };
    });
  }

  /** Confirma ou ajusta o valor (e o vencimento) da despesa programada: amount e dueDate. */
  @Post(':id/amount')
  @HttpCode(200)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  async amount(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const expenseId = requireUuid(id);
    const body = asBody(rawBody);
    const dueDate = body.dueDate === undefined || body.dueDate === null || body.dueDate === '' ? null : body.dueDate;
    if (dueDate !== null && (typeof dueDate !== 'string' || !DAY.test(dueDate))) throw new AppError('FA265');
    const data = { amount: decimal(body.amount, 'FA265'), dueDate };
    await this.database.withContext((client) => client.query('SELECT app.confirm_expense_amount($1, $2::jsonb)', [expenseId, JSON.stringify(data)]));
    return { status: 'ok' };
  }

  /** Informa ou corrige os impostos da despesa: taxes [{kind, base, rate, amount, creditable}]. */
  @Post(':id/taxes')
  @HttpCode(200)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  async taxes(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const expenseId = requireUuid(id);
    const taxes = taxesOf(asBody(rawBody).taxes);
    await this.database.withContext((client) => client.query('SELECT app.set_expense_taxes($1, $2::jsonb)', [expenseId, JSON.stringify(taxes)]));
    return { status: 'ok' };
  }

  @Post(':id/cancel')
  @HttpCode(200)
  @Throttle({ default: { limit: 30, ttl: 60_000 } })
  async cancel(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const expenseId = requireUuid(id);
    const { reason } = asBody(rawBody);
    if (typeof reason !== 'string' || reason.length > 300) throw new AppError('FA302');
    await this.database.withContext((client) => client.query('SELECT app.cancel_expense($1, $2)', [expenseId, reason]));
    return { status: 'ok' };
  }
}

/** Programações das despesas: lista, cria e altera. Salvar já lança o que falta; os meses seguintes são da rotina. */
@Controller('admin/expense-schedules')
@UseGuards(SessionGuard)
export class ExpenseSchedulesController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  list() {
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.expense_schedules() AS x')).rows[0].x,
    );
  }

  private async save(id: string | null, rawBody: unknown) {
    const body = asBody(rawBody);
    const month = (value: unknown, optional: boolean) => {
      if (optional && (value === undefined || value === null || value === '')) return null;
      if (typeof value !== 'string' || !MONTH.test(value)) throw new AppError('FA272');
      return value;
    };
    if (typeof body.dueDay !== 'number' || !Number.isInteger(body.dueDay)) throw new AppError('FA272');
    if (typeof body.amountKind !== 'string' || body.amountKind.length > 20) throw new AppError('FA272');
    if (body.isActive !== undefined && typeof body.isActive !== 'boolean') throw new AppError('FA272');
    if (body.description !== undefined && body.description !== null && (typeof body.description !== 'string' || body.description.length > 200)) {
      throw new AppError('FA272');
    }
    let amount: number;
    try {
      amount = decimal(body.amount, 'FA265');
    } catch {
      throw new AppError('FA272');
    }
    const senderEmail = body.senderEmail === undefined || body.senderEmail === null ? '' : body.senderEmail;
    if (typeof senderEmail !== 'string' || senderEmail.length > 254) throw new AppError('FA272');
    const data = {
      type: requireUuid(body.type),
      branch: requireUuid(body.branch),
      supplier: requireUuid(body.supplier),
      description: typeof body.description === 'string' ? body.description.trim() || null : null,
      dueDay: body.dueDay,
      amount,
      amountKind: body.amountKind,
      allocations: body.allocations === undefined || body.allocations === null ? [] : list(body.allocations, 200).map((item) => {
        if (typeof item.branch !== 'string') throw new AppError('FA265');
        return { branch: requireUuid(item.branch), percent: decimal(item.percent, 'FA266') };
      }),
      startsOn: month(body.startsOn, false),
      endsOn: month(body.endsOn, true),
      isActive: body.isActive ?? true,
      senderEmail: senderEmail || null,
    };
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ x: { id: string; due_dates: string[] } }>('SELECT app.program_expense($1, $2::jsonb) AS x', [id, JSON.stringify(data)]);
      return { id: rows[0].x.id, dueDates: rows[0].x.due_dates };
    });
  }

  @Post()
  @HttpCode(201)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  create(@RequestBody() rawBody: unknown) {
    return this.save(null, rawBody);
  }

  @Post(':id')
  @HttpCode(200)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  update(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    return this.save(requireUuid(id), rawBody);
  }
}

/** Tipos de despesa do grupo: cria e altera (nome, ativo e obrigatório para as filiais). A lista vem em admin/expenses/options. */
@Controller('admin/expense-types')
@UseGuards(SessionGuard)
export class ExpenseTypesController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  private async save(id: string | null, rawBody: unknown) {
    const body = asBody(rawBody);
    if (typeof body.name !== 'string' || body.name.length > 200) throw new AppError('FA271');
    if (body.isActive !== undefined && typeof body.isActive !== 'boolean') throw new AppError('FA271');
    if (body.isRequired !== undefined && typeof body.isRequired !== 'boolean') throw new AppError('FA271');
    const data = {
      name: body.name,
      ...(body.isActive === undefined ? {} : { isActive: body.isActive }),
      ...(body.isRequired === undefined ? {} : { isRequired: body.isRequired }),
    };
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>('SELECT app.save_expense_type($1, $2::jsonb) AS id', [id, JSON.stringify(data)]);
      return { id: rows[0].id };
    });
  }

  @Post()
  @HttpCode(201)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  create(@RequestBody() rawBody: unknown) {
    return this.save(null, rawBody);
  }

  @Post(':id')
  @HttpCode(200)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  update(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    return this.save(requireUuid(id), rawBody);
  }
}
