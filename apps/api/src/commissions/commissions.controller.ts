import { Controller, Get, Inject, Param, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const DAY = /^\d{4}-\d{2}-\d{2}$/;

function period(from?: string, to?: string): [string, string] {
  if (!from || !to || !DAY.test(from) || !DAY.test(to) || Number.isNaN(Date.parse(`${from}T00:00:00Z`)) || Number.isNaN(Date.parse(`${to}T00:00:00Z`))) {
    throw new AppError('FA005');
  }
  return [from, to];
}
const optionalUuid = (value?: string) => (value ? requireUuid(value) : undefined);

/**
 * Comissões dos vendedores: resumo do período e extrato venda a venda. O cálculo, as regras e quem
 * vê o quê ficam no banco (quem não tem commissions.view vê só a própria comissão).
 */
@Controller('admin/commissions')
@UseGuards(SessionGuard)
export class CommissionsController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  /** Resumo do período (datas de Brasília), por vendedor. */
  @Get()
  summary(@Query('from') from?: string, @Query('to') to?: string, @Query('branch') branch?: string, @Query('seller') seller?: string) {
    const [start, end] = period(from, to);
    const filters = { branch: optionalUuid(branch), seller: optionalUuid(seller) };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.commission_summary($1::date, $2::date, $3::jsonb) AS x', [start, end, JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Extrato de um vendedor no período, linha a linha. */
  @Get(':sellerId')
  statement(@Param('sellerId') sellerId: string, @Query('from') from?: string, @Query('to') to?: string, @Query('branch') branch?: string) {
    const seller = requireUuid(sellerId);
    const [start, end] = period(from, to);
    const filters = { branch: optionalUuid(branch) };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.commission_statement($1, $2::date, $3::date, $4::jsonb) AS x', [seller, start, end, JSON.stringify(filters)])).rows[0].x,
    );
  }
}
