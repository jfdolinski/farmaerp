import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const DAY = /^\d{4}-\d{2}-\d{2}$/;
const DESTINATIONS = new Set(['credit', 'agreement', 'cash', 'store_credit', 'all']);

function optionalDay(value?: string): string | null {
  if (value === undefined || value === '') return null;
  if (!DAY.test(value) || Number.isNaN(Date.parse(`${value}T00:00:00Z`))) throw new AppError('FA005');
  return value;
}

/** Devoluções feitas nos caixas e o prazo de devolução da filial. Quem vê e quem muda é decidido no banco. */
@Controller('admin')
@UseGuards(SessionGuard)
export class ReturnsController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
  ) {}

  @Get('returns')
  list(
    @Query('branch') branch?: string,
    @Query('from') from?: string,
    @Query('to') to?: string,
    @Query('destination') destination = 'all',
  ) {
    if (!DESTINATIONS.has(destination)) throw new AppError('FA005');
    const params = [branch ? requireUuid(branch) : null, optionalDay(from), optionalDay(to), destination === 'all' ? null : destination];
    return this.database.withContext(
      async (client) => (await client.query('SELECT * FROM app.list_returns($1, $2, $3, $4)', params)).rows,
    );
  }

  @Get('returns/:id')
  detail(@Param('id') id: string) {
    const returnId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ detail: unknown }>('SELECT app.return_detail($1) AS detail', [returnId]);
      if (rows[0].detail === null) throw new AppError('FA006');
      return rows[0].detail;
    });
  }

  @Post('branches/:id/return-days')
  @HttpCode(200)
  async returnDays(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const branchId = requireUuid(id);
    const days = asBody(rawBody).days;
    if (typeof days !== 'number' || !Number.isInteger(days)) throw new AppError('FA899');
    await this.database.withContext((client) => client.query('SELECT app.set_branch_return_days($1, $2)', [branchId, days]));
    return { status: 'ok' };
  }

  /** Margem mínima da venda na filial: percentual (vazio desliga) e se aceita liberação. */
  @Post('branches/:id/min-margin')
  @HttpCode(200)
  async minMargin(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const branchId = requireUuid(id);
    const { percent, allowRelease } = asBody(rawBody);
    if (percent !== null && (typeof percent !== 'number' || !Number.isFinite(percent))) throw new AppError('FA556');
    if (typeof allowRelease !== 'boolean') throw new AppError('FA556');
    await this.database.withContext((client) =>
      client.query('SELECT app.set_branch_min_margin($1, $2, $3)', [branchId, percent, allowRelease]),
    );
    return { status: 'ok' };
  }

  /**
   * Faixas da lucratividade do item na filial: três percentuais em ordem decrescente (azul, verde,
   * amarelo), ou os três vazios para desligar o indicador.
   */
  @Post('branches/:id/profit-bands')
  @HttpCode(200)
  async profitBands(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const branchId = requireUuid(id);
    const { blue, green, yellow } = asBody(rawBody);
    for (const value of [blue, green, yellow]) {
      if (value !== null && (typeof value !== 'number' || !Number.isFinite(value))) throw new AppError('FA562');
    }
    await this.database.withContext((client) =>
      client.query('SELECT app.set_branch_profit_bands($1, $2, $3, $4)', [branchId, blue, green, yellow]),
    );
    return { status: 'ok' };
  }
}
