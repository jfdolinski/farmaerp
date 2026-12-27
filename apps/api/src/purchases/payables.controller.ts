import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Patch, Post, Query, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, paymentCode, requireUuid } from '../common/parse.js';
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

/** Vencimento e número de boleto opcionais da mescla e da divisão. */
function optionalTitleDay(value: unknown): string | undefined {
  if (value === undefined || value === null || value === '') return undefined;
  if (typeof value !== 'string' || !DAY.test(value) || Number.isNaN(Date.parse(`${value}T00:00:00Z`))) throw new AppError('FA361');
  return value;
}
function optionalTitleNumber(value: unknown): string | undefined {
  if (value === undefined || value === null || value === '') return undefined;
  if (typeof value !== 'string' || value.length > 60) throw new AppError('FA361');
  return value;
}

/** Contas a pagar das notas de entrada e das despesas: lista, baixa, estorno, ajuste, exclusão, mescla e divisão. Regras e permissões no banco. */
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
    @Query('terms') terms?: string,
  ) {
    if (status !== undefined && status !== '' && !STATUSES.has(status)) throw new AppError('FA005');
    if (origin !== undefined && origin !== '' && !ORIGINS.has(origin)) throw new AppError('FA005');
    // off: só os títulos fora do combinado com o fornecedor.
    if (terms !== undefined && terms !== '' && terms !== 'off') throw new AppError('FA005');
    const filters = {
      status: status || undefined,
      branch: branch ? requireUuid(branch) : undefined,
      supplier: supplier ? requireUuid(supplier) : undefined,
      from: optionalDay(from),
      to: optionalDay(to),
      suppliers: idList(suppliers),
      expenseTypes: idList(expenseTypes),
      origin: origin || undefined,
      terms: terms || undefined,
    };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.payables($1::jsonb) AS x', [JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Lê o código de barras ou a linha digitável (code): valor, vencimento, banco e o título que já o usa. */
  @Post('code')
  @HttpCode(200)
  @Throttle({ default: { limit: 240, ttl: 60_000 } })
  code(@RequestBody() rawBody: unknown) {
    const code = paymentCode(asBody(rawBody).code);
    if (code === null) throw new AppError('FA443');
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.read_payment_code($1) AS x', [code])).rows[0].x,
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
   * Mescla títulos de nota do mesmo fornecedor e da mesma filial num boleto só (permissão payables.edit):
   * ids (2 a 50), dueDate e number opcionais. Os títulos de origem continuam ligados às notas deles.
   */
  @Post('merge')
  @HttpCode(201)
  @Throttle({ default: { limit: 30, ttl: 60_000 } })
  async merge(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (!Array.isArray(body.ids) || body.ids.length < 2 || body.ids.length > 50) throw new AppError('FA361');
    const ids = body.ids.map((id) => requireUuid(id));
    const data = { dueDate: optionalTitleDay(body.dueDate), number: optionalTitleNumber(body.number) };
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>('SELECT app.merge_payables($1::uuid[], $2::jsonb) AS id', [ids, JSON.stringify(data)]);
      return { id: rows[0].id };
    });
  }

  /** Desfaz a mescla: o boleto mesclado sai e os títulos de origem voltam. */
  @Post(':id/unmerge')
  @HttpCode(200)
  @Throttle({ default: { limit: 30, ttl: 60_000 } })
  async unmerge(@Param('id') id: string) {
    const payableId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ n: number }>('SELECT app.unmerge_payable($1) AS n', [payableId]);
      return { restored: rows[0].n };
    });
  }

  /**
   * Divide um título em aberto em partes que somam o valor dele (permissão payables.edit): parts (2 a 24),
   * cada uma com amount, dueDate e number opcional. As partes ficam na mesma nota ou despesa.
   */
  @Post(':id/split')
  @HttpCode(201)
  @Throttle({ default: { limit: 30, ttl: 60_000 } })
  async split(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const payableId = requireUuid(id);
    const body = asBody(rawBody);
    if (!Array.isArray(body.parts) || body.parts.length < 2 || body.parts.length > 24) throw new AppError('FA361');
    const parts = body.parts.map((raw) => {
      const part = asBody(raw);
      const value = part.amount;
      const amount = typeof value === 'number' ? value : typeof value === 'string' && /^\d{1,13}(\.\d{1,2})?$/.test(value) ? Number(value) : Number.NaN;
      const dueDate = optionalTitleDay(part.dueDate);
      if (!Number.isFinite(amount) || amount <= 0 || dueDate === undefined) throw new AppError('FA361');
      return { amount, dueDate, number: optionalTitleNumber(part.number) };
    });
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ ids: string[] }>('SELECT app.split_payable($1, $2::jsonb) AS ids', [payableId, JSON.stringify(parts)]);
      return { ids: rows[0].ids };
    });
  }

  /**
   * Edição na linha (permissão payables.edit): só o que vier muda. dueDate, number, amount, discount,
   * surcharge, bankFee, barcode (código de barras ou linha digitável; vazio tira) e reason (obrigatório para mudar o valor de título de nota).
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
    if (body.barcode !== undefined) data.barcode = paymentCode(body.barcode);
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
