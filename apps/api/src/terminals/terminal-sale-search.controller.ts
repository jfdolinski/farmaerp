import { Controller, Get, Inject, Param, Query, UseGuards } from '@nestjs/common';
import { requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { TerminalGuard } from './terminal.guard.js';

const LIST = /^[a-z_]+(,[a-z_]+)*$/;

/** Lista separada por vírgula (tipos ou situações); vazia ou ausente é "todos". */
function csv(value: unknown): string[] {
  if (value === undefined || value === '') return [];
  if (typeof value !== 'string' || value.length > 100 || !LIST.test(value)) throw new AppError('FA005');
  return value.split(',');
}

function instant(value: unknown): string {
  if (typeof value !== 'string' || value.length > 40 || Number.isNaN(Date.parse(value))) throw new AppError('FA005');
  return value;
}

/**
 * Filtro da consulta de vendas do caixa: período (from, to), tipos (nfce, nfe, quote), situações
 * (authorized, canceled, returned) e limite. O banco confere os valores e o período (FA709).
 */
export function saleSearchFilter(query: Record<string, unknown>) {
  const limit = query.limit === undefined ? undefined : Number(query.limit);
  if (limit !== undefined && !Number.isInteger(limit)) throw new AppError('FA005');
  return {
    from: instant(query.from),
    to: instant(query.to),
    types: csv(query.types),
    statuses: csv(query.statuses),
    ...(limit === undefined ? {} : { limit }),
  };
}

/**
 * Consulta de vendas no caixa (só com internet): vendas e orçamentos da filial do terminal. Quem
 * está no caixa vai em userId; o banco confere a permissão de consultar vendas no PDV.
 */
@Controller('terminals/sale-search')
@UseGuards(TerminalGuard)
export class TerminalSaleSearchController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  list(@Query() query: Record<string, unknown>) {
    const userId = requireUuid(query.userId);
    const filter = saleSearchFilter(query);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ result: unknown }>('SELECT app.pdv_sales_search($1, $2::jsonb) AS result', [userId, JSON.stringify(filter)]);
      return rows[0].result;
    });
  }

  @Get(':kind/:id')
  detail(@Param('kind') kind: string, @Param('id') id: string, @Query('userId') userId: unknown) {
    if (kind !== 'sale' && kind !== 'quote') throw new AppError('FA005');
    const user = requireUuid(userId);
    const target = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ result: unknown }>('SELECT app.pdv_sale_search_detail($1, $2, $3) AS result', [user, kind, target]);
      return rows[0].result;
    });
  }
}
