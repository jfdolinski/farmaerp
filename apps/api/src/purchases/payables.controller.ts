import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Query, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const DAY = /^\d{4}-\d{2}-\d{2}$/;
const STATUSES = new Set(['open', 'overdue', 'paid', 'all']);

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
  ) {
    if (status !== undefined && status !== '' && !STATUSES.has(status)) throw new AppError('FA005');
    const filters = {
      status: status || undefined,
      branch: branch ? requireUuid(branch) : undefined,
      supplier: supplier ? requireUuid(supplier) : undefined,
      from: optionalDay(from),
      to: optionalDay(to),
    };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.payables($1::jsonb) AS x', [JSON.stringify(filters)])).rows[0].x,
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
