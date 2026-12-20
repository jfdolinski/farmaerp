import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Patch, Post, Query, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const DAY = /^\d{4}-\d{2}-\d{2}$/;
const STATUSES = new Set(['open', 'overdue', 'paid', 'all']);
const ORIGINS = new Set(['all', 'invoice', 'expense']);

/** Lista de ids separados por vírgula (até 200); vazio vale sem filtro. */
const idList = (value?: string) => {
  if (value === undefined || value === '') return undefined;
  const ids = value.split(',').filter(Boolean);
  if (ids.length > 200) throw new AppError('FA005');
  return ids.map((id) => requireUuid(id));
};

const optionalDay = (value?: string) => {
  if (value === undefined || value === '') return undefined;
  if (!DAY.test(value) || Number.isNaN(Date.parse(`${value}T00:00:00Z`))) throw new AppError('FA005');
  return value;
};
/** Valor em reais com até 2 casas (número ou texto "12.34"); ausente vale 0 quando [optional]. */
function money(value: unknown, optional = false): number {
  if ((value === undefined || value === null || value === '') && optional) return 0;
  const number = typeof value === 'number' ? value : typeof value === 'string' && /^\d{1,13}(\.\d{1,2})?$/.test(value) ? Number(value) : Number.NaN;
  if (!Number.isFinite(number)) throw new AppError('FA659');
  return number;
}

/** Contas a pagar das notas de entrada e das despesas: lista, baixa, estorno e ajuste. Regras e permissões no banco. */
@Controller('admin/payables')
@UseGuards(SessionGuard)
export class PayablesController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  list(
    @Query('status') status?: string,
    @Query('branch') branch?: string,
    @Query('supplier') supplier?: string,
    @Query('from') from?: string,
    @Query('to') to?: string,
    @Query('suppliers') suppliers?: string,
    @Query('expenseTypes') expenseTypes?: string,
    @Query('origin') origin?: string,
  ) {
    if (status !== undefined && status !== '' && !STATUSES.has(status)) throw new AppError('FA005');
    if (origin !== undefined && origin !== '' && !ORIGINS.has(origin)) throw new AppError('FA005');
    const filters = {
      status: status || undefined,
      branch: branch ? requireUuid(branch) : undefined,
      supplier: supplier ? requireUuid(supplier) : undefined,
      from: optionalDay(from),
      to: optionalDay(to),
      suppliers: idList(suppliers),
      expenseTypes: idList(expenseTypes),
      origin: origin || undefined,
    };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.payables($1::jsonb) AS x', [JSON.stringify(filters)])).rows[0].x,
    );
  }

  /**
   * Baixa de vários títulos pelo saldo de cada um: ids, paidOn, method, note. Ou todos, ou nenhum: com
   * algum recusado a resposta traz paid 0 e a lista failed (id e código do erro de cada um).
   */
  @Post('payments')
  @HttpCode(200)
  @Throttle({ default: { limit: 30, ttl: 60_000 } })
  async payMany(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (!Array.isArray(body.ids) || body.ids.length === 0 || body.ids.length > 200) throw new AppError('FA659');
    const ids = body.ids.map((id) => requireUuid(id));
    if (typeof body.paidOn !== 'string' || !DAY.test(body.paidOn)) throw new AppError('FA659');
    if (typeof body.method !== 'string' || body.method.length > 20) throw new AppError('FA659');
    if (body.note !== undefined && body.note !== null && (typeof body.note !== 'string' || body.note.length > 300)) throw new AppError('FA659');
    const data = { paidOn: body.paidOn, method: body.method, note: typeof body.note === 'string' ? body.note : null };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.pay_payables($1::uuid[], $2::jsonb) AS x', [ids, JSON.stringify(data)])).rows[0].x,
    );
  }

  /**
   * Exclusão lógica de títulos em aberto (permissão payables.delete): ids e reason. Ou todos, ou nenhum:
   * com algum recusado a resposta traz deleted 0 e a lista failed (id e código do erro de cada um).
   */
  @Post('delete')
  @HttpCode(200)
  @Throttle({ default: { limit: 30, ttl: 60_000 } })
  async deleteMany(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (!Array.isArray(body.ids) || body.ids.length === 0 || body.ids.length > 200) throw new AppError('FA361');
    const ids = body.ids.map((id) => requireUuid(id));
    if (typeof body.reason !== 'string' || body.reason.trim().length < 5 || body.reason.length > 300) throw new AppError('FA382');
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.delete_payables($1::uuid[], $2) AS x', [ids, body.reason])).rows[0].x,
    );
  }

  /**
   * Edição na linha (permissão payables.edit): só o que vier muda. dueDate, number, amount, discount,
   * surcharge, bankFee e reason (obrigatório para mudar o valor de título de nota).
   */
  @Patch(':id')
  @Throttle({ default: { limit: 120, ttl: 60_000 } })
  async edit(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const payableId = requireUuid(id);
    const body = asBody(rawBody);
    const data: Record<string, unknown> = {};
    if (body.dueDate !== undefined) {
      if (typeof body.dueDate !== 'string' || !DAY.test(body.dueDate)) throw new AppError('FA361');
      data.dueDate = body.dueDate;
    }
    if (body.number !== undefined) {
      if (body.number !== null && (typeof body.number !== 'string' || body.number.length > 60)) throw new AppError('FA361');
      data.number = body.number;
    }
    for (const key of ['amount', 'discount', 'surcharge', 'bankFee'] as const) {
      const value = body[key];
      if (value === undefined) continue;
      const number = typeof value === 'number' ? value : typeof value === 'string' && /^\d{1,13}(\.\d{1,2})?$/.test(value) ? Number(value) : Number.NaN;
      if (!Number.isFinite(number)) throw new AppError('FA361');
      data[key] = number;
    }
    if (body.reason !== undefined && body.reason !== null) {
      if (typeof body.reason !== 'string' || body.reason.length > 300) throw new AppError('FA361');
      data.reason = body.reason;
    }
    if (Object.keys(data).filter((key) => key !== 'reason').length === 0) throw new AppError('FA361');
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.edit_payable($1, $2::jsonb) AS x', [payableId, JSON.stringify(data)])).rows[0].x,
    );
  }

  /** Baixa: paidOn, principal, interest, discount, method, note. */
  @Post(':id/payments')
  @HttpCode(201)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  async pay(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const payableId = requireUuid(id);
    const body = asBody(rawBody);
    if (typeof body.paidOn !== 'string' || !DAY.test(body.paidOn)) throw new AppError('FA659');
    if (typeof body.method !== 'string' || body.method.length > 20) throw new AppError('FA659');
    if (body.note !== undefined && body.note !== null && (typeof body.note !== 'string' || body.note.length > 300)) throw new AppError('FA659');
    const data = {
      paidOn: body.paidOn,
      principal: money(body.principal),
      interest: money(body.interest, true),
      discount: money(body.discount, true),
      method: body.method,
      note: typeof body.note === 'string' ? body.note : null,
    };
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>('SELECT app.pay_payable($1, $2::jsonb) AS id', [payableId, JSON.stringify(data)]);
      return { id: rows[0].id };
    });
  }

  /** Muda o desconto, o acréscimo e a taxa de boleto de um título sem baixa: discount, surcharge, bankFee, reason. */
  @Post(':id/adjustments')
  @HttpCode(200)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  async adjust(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const payableId = requireUuid(id);
    const body = asBody(rawBody);
    if (body.reason !== undefined && body.reason !== null && (typeof body.reason !== 'string' || body.reason.length > 300)) throw new AppError('FA343');
    const adjustment = (value: unknown) => {
      if (value === undefined || value === null || value === '') return 0;
      const number = typeof value === 'number' ? value : typeof value === 'string' && /^\d{1,13}(\.\d{1,2})?$/.test(value) ? Number(value) : Number.NaN;
      if (!Number.isFinite(number)) throw new AppError('FA343');
      return number;
    };
    const data = {
      discount: adjustment(body.discount),
      surcharge: adjustment(body.surcharge),
      bankFee: adjustment(body.bankFee),
      reason: typeof body.reason === 'string' ? body.reason : null,
    };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.set_payable_adjustments($1, $2::jsonb) AS x', [payableId, JSON.stringify(data)])).rows[0].x,
    );
  }

  @Post('payments/:id/reverse')
  @HttpCode(200)
  @Throttle({ default: { limit: 30, ttl: 60_000 } })
  async reverse(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const paymentId = requireUuid(id);
    const { reason } = asBody(rawBody);
    if (typeof reason !== 'string' || reason.length > 300) throw new AppError('FA302');
    await this.database.withContext((client) => client.query('SELECT app.reverse_payable_payment($1, $2)', [paymentId, reason]));
    return { status: 'ok' };
  }
}
