import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const DAY = /^\d{4}-\d{2}-\d{2}$/;
/** Aberto no PDV, em conferência (fechado no PDV) e fechado (conferência concluída). */
const STATUSES = new Set(['open', 'review', 'closed', 'all']);
const SOURCES = new Set(['sale', 'credit', 'delivery']);

function optionalDay(value?: string): string | null {
  if (value === undefined || value === '') return null;
  if (!DAY.test(value) || Number.isNaN(Date.parse(`${value}T00:00:00Z`))) throw new AppError('FA005');
  return value;
}

/** Fechamento de caixa: extrato por forma de pagamento e a conferência. Quem vê e quem muda é decidido no banco. */
@Controller('admin/cash-sessions')
@UseGuards(SessionGuard)
export class CashSessionsController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
  ) {}

  @Get()
  list(
    @Query('branch') branch?: string,
    @Query('from') from?: string,
    @Query('to') to?: string,
    @Query('status') status = 'all',
  ) {
    if (!STATUSES.has(status)) throw new AppError('FA005');
    const params = [branch ? requireUuid(branch) : null, optionalDay(from), optionalDay(to), status === 'all' ? null : status];
    return this.database.withContext(
      async (client) => (await client.query('SELECT * FROM app.list_cash_sessions($1, $2, $3, $4)', params)).rows,
    );
  }

  @Get(':id')
  detail(@Param('id') id: string) {
    const sessionId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ detail: unknown }>('SELECT app.cash_session_detail($1) AS detail', [sessionId]);
      if (rows[0].detail === null) throw new AppError('FA006');
      return rows[0].detail;
    });
  }

  /** Troca a forma de um pagamento: forma cadastrada na venda; tipo no crediário e na baixa da entrega. */
  @Post(':id/payment')
  @HttpCode(200)
  changePayment(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (typeof body.source !== 'string' || !SOURCES.has(body.source)) throw new AppError('FA005');
    const sale = body.source === 'sale';
    if (!sale && typeof body.method !== 'string') throw new AppError('FA005');
    return this.run('SELECT app.change_cash_payment($1, $2, $3, $4, $5)', [
      requireUuid(id), body.source, requireUuid(body.paymentId), sale ? null : body.method, sale ? requireUuid(body.formId) : null,
    ]);
  }

  /** Corrige o valor informado pelo operador, com motivo. */
  @Post(':id/counts')
  @HttpCode(200)
  changeCounts(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    return this.run('SELECT app.change_cash_counts($1, $2::jsonb, $3)', [
      requireUuid(id), JSON.stringify(asBody(body.counts)), typeof body.reason === 'string' ? body.reason : null,
    ]);
  }

  @Post(':id/finish')
  @HttpCode(200)
  finish(@Param('id') id: string) {
    return this.run('SELECT app.finish_cash_review($1)', [requireUuid(id)]);
  }

  @Post(':id/reopen')
  @HttpCode(200)
  reopen(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    return this.run('SELECT app.reopen_cash_review($1, $2)', [requireUuid(id), typeof body.reason === 'string' ? body.reason : null]);
  }

  private async run(sql: string, params: unknown[]) {
    await this.database.withContext((client) => client.query(sql, params));
    return { status: 'ok' };
  }
}
