import { Body as RequestBody, Controller, Get, HttpCode, Inject, Post, Put, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const MONTH = /^\d{4}-(0[1-9]|1[0-2])$/;
const optionalUuid = (value: unknown) => (value === undefined || value === null || value === '' ? null : requireUuid(value));

function requireMonth(value: unknown): string {
  if (typeof value !== 'string' || !MONTH.test(value)) throw new AppError('FA005');
  return `${value}-01`;
}

/**
 * Cadastro de metas: crescimento padrão por indicador (rede e filial) e as metas do mês, calculadas
 * sobre a base ou mudadas à mão. O cálculo, a permissão e a validação ficam no banco.
 */
@Controller('admin/goals')
@UseGuards(SessionGuard)
export class GoalGrowthController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  sheet(@Query('month') month?: string, @Query('branch') branch?: string) {
    const params = [requireMonth(month), optionalUuid(branch)];
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.goal_sheet($1::date, $2) AS x', params)).rows[0].x,
    );
  }

  /** Base e percentuais. Só muda o que vier. */
  @Put('growth')
  async growth(@RequestBody() rawBody: unknown) {
    const { base, network, branches } = asBody(rawBody);
    const data = JSON.stringify({ base, network, branches });
    await this.database.withContext((client) => client.query('SELECT app.save_goal_growth($1::jsonb)', [data]));
    return { ok: true };
  }

  /** Cria as metas que faltam no mês e refaz as automáticas. */
  @Post('generate')
  @HttpCode(200)
  generate(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const params = [requireMonth(body.month), optionalUuid(body.branchId)];
    return this.database.withContext(async (client) => ({
      changed: (await client.query<{ n: number }>('SELECT app.generate_goals($1::date, $2) AS n', params)).rows[0].n,
    }));
  }

  /** Grava as metas mudadas na tela, todas ou nenhuma. */
  @Put()
  save(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const month = requireMonth(body.month);
    if (!Array.isArray(body.goals)) throw new AppError('FA005');
    const rows = body.goals.map((raw: unknown) => {
      const goal = asBody(raw);
      return {
        branch_id: requireUuid(goal.branchId),
        seller_id: optionalUuid(goal.sellerId),
        indicator: goal.indicator,
        amount: goal.amount ?? null,
        automatic: goal.automatic === true,
      };
    });
    return this.database.withContext(async (client) => ({
      changed: (await client.query<{ n: number }>('SELECT app.save_goals($1::date, $2::jsonb) AS n', [month, JSON.stringify(rows)])).rows[0].n,
    }));
  }
}
