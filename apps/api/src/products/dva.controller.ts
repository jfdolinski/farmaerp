import { Body as RequestBody, Controller, Delete, Get, HttpCode, Inject, Param, Post, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, type Body, requireMoney, requireText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const MONTH = /^\d{4}-(0[1-9]|1[0-2])$/;

function branchIds(body: Body): string[] {
  const value = body.branchIds;
  if (!Array.isArray(value) || value.length > 500) throw new AppError('FA005');
  return value.map((id) => requireUuid(id));
}

/** Desconto DVA: verba do mês por loja, concorrentes e lançamentos. Regras e permissões no banco. */
@Controller('admin/dva')
@UseGuards(SessionGuard)
export class DvaController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  panel(@Query('month') month?: string, @Query('branch') branch?: string) {
    if (typeof month !== 'string' || !MONTH.test(month)) throw new AppError('FA005');
    const branchId = branch ? requireUuid(branch) : null;
    return this.database.withContext(async (client) =>
      (await client.query<{ result: unknown }>('SELECT app.dva_panel($1, $2) AS result', [`${month}-01`, branchId])).rows[0].result,
    );
  }

  /** Verba deste mês em diante nas lojas escolhidas; zero desliga. */
  @Post('budget')
  @HttpCode(200)
  async budget(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const data = {
      branchIds: branchIds(body),
      amount: requireMoney(body.amount),
      maxPerSale: body.maxPerSale === undefined || body.maxPerSale === null ? null : requireMoney(body.maxPerSale),
    };
    await this.database.withContext((client) => client.query('SELECT app.set_dva_budget($1::jsonb)', [JSON.stringify(data)]));
    return { status: 'ok' };
  }

  @Post('competitors')
  @HttpCode(200)
  async createCompetitor(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const data = { branchIds: branchIds(body), name: requireText(body, 'name', 60) };
    await this.database.withContext((client) => client.query('SELECT app.create_dva_competitor($1::jsonb)', [JSON.stringify(data)]));
    return { status: 'ok' };
  }

  @Delete('competitors/:id')
  async removeCompetitor(@Param('id') id: string) {
    const competitorId = requireUuid(id);
    await this.database.withContext((client) => client.query('SELECT app.remove_dva_competitor($1)', [competitorId]));
    return { status: 'ok' };
  }
}
